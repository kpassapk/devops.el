;;; devops.el --- Infrastructure as an org file -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kyle S Passarelli

;; Author: Kyle S Passarelli <kyle.passarelli@gmail.com>
;; Assisted-by: Claude:claude-opus-5-5
;; Maintainer: Kyle S Passarelli <kyle.passarelli@gmail.com>
;; URL: https://github.com/kpassapk/devops.el
;; Version: 0.1.0
;; Package-Requires: ((emacs "31.1"))
;; Keywords: tools, processes, outlines

;; This package is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation; either version 3, or (at your option)
;; any later version.

;; This package is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:
;;
;; `devops.el' adds TARGET syntax to org-babel:
;;
;;   #+TARGET: web /ssh:web1.example.com:
;;   #+TARGET: db /ssh:db1.example.com:
;;
;;   * Check the web server                  :web:
;;   #+begin_src sh
;;   hostname
;;   #+end_src
;;
;;   #+RESULTS:
;;   : web1
;; 
;; The package provides features that can be loaded separately:
;;
;; (require 'devops)
;;   Run and tangle org-babel blocks on remote machines, chosen by
;;   heading tag.  Main entrypoint is `devops-mode'.
;;
;; (require 'devops-drift)
;;   Detect drift between tangled blocks and the files on each
;;   target.  Main entrypoint is `devops-drift'.
;; 
;; (require 'devops-lob)
;;   Tools for `#+call:': per heading, from the files its :TOOLS:
;;   property names, with `devops-lob-mode' on; or a project's
;;   tools.org, loaded by hand with `devops-lob-load-project-tools'.
;;
;; Commands, on the heading at point:
;;
;; - `devops-tangle'             tangle the heading's blocks to its target
;; - `devops-visit-file'         open tangled source block in the target
;; - `devops-open-terminal-dwim' open a terminal at the target
;; - `devops-run-in-terminal'    run the block in a ghostel terminal
;;                               at the target
;; - `devops-drift'              (if loaded) report diff between blocks
;;                               and tangled files
;;
;; Links:
;;
;; - [[target:TAG:PATH]]         PATH under TAG's target: a file, or a
;;                               page when the target is a URL
;;
;; If async is enabled (recommended)
;; - `devops-goto-session'       show the target's shell session
;; - `devops-restart-session'    kill the target's sessions
;;
;; Options:
;;
;; - `devops-enable-session-async'  run blocks in async session pool
;;
;; For packages that build on it:
;;
;; - `devops-tangle-at'         tangle a heading, noninteractively
;; - `devops-tangle-plan'       what a tangle would write, running nothing
;; - `devops-command-functions' called after each tangle and drift check
;;
;; Please report issues at
;; https://github.com/kpassapk/devops.el/issues

;;; Code:

(require 'cl-lib)  ; cl-progv
(require 'comint)  ; comint-check-proc
(require 'org)
(require 'org-element)  ; org-element-property / org-element-at-point
(require 'ob-comint)
(require 'ob-tangle)    ; advised below: org-babel-tangle-collect-blocks
(require 'tramp)  ; tramp-tramp-file-p / tramp-dissect-file-name etc. are used
                  ; below; autoloaded interactively but not under `emacs -Q'.

(defgroup devops nil
  "Manage infrastructure as org files."
  :group 'tools
  :prefix "devops-")

(defcustom devops-terminal-program 'ghostty
  "Terminal program `devops-open-terminal-dwim' opens target locations in.
`ghostty' is an external terminal, which reaches a remote target by
running ssh.  `ghostel' is a terminal inside Emacs, from the ghostel
package, which reaches it through TRAMP."
  :type '(choice (const :tag "Ghostty (external)" ghostty)
                 (const :tag "Ghostel (inside Emacs)" ghostel))
  :group 'devops)

(defcustom devops-enable-session-async nil
  "When non-nil, run blocks under a target-tagged heading in an async session.
A src block then gets `:session' and `:async' injected alongside its
`:dir'.  Blocks will print a UUID on execution; this UUID gets replaced
by the result once the command finishes.

A shell block's commands read their standard input from /dev/null, see
`devops--detach-stdin'.  If a command never finishes, use
`devops-goto-session' / `devops-restart-session' to recover.

This is off by default, since it changes behavior for blocks that
are not idempotent.  It is also turned off for `:results value'."
  :type 'boolean
  :group 'devops)

(defcustom devops-session-pool-size 2
  "How many sessions one target may run blocks in at once.
A block runs in the first idle session of its target's pool, so blocks
run one after another all land in the first.  When every session is
busy, running another block is an error.

The sessions share nothing: a block must not rely on a `cd' or an
`export' from an earlier one."
  :type 'natnum
  :group 'devops)

(defcustom devops-async-session-languages '("sh" "bash" "shell" "python")
  "Languages that support `:session' + `:async' injected."
  :type '(repeat string)
  :group 'devops)

(defvar devops--inhibit-async nil
  "When non-nil, do not inject `:session' or `:async'.
Bound by `devops-with-sync' around tangling and drift checks.")

(defmacro devops-with-sync (&rest body)
  "Run BODY with async injection inhibited."
  (declare (indent 0) (debug t))
  `(let ((devops--inhibit-async t))
     ,@body))

(defun devops-user-run-p ()
  "Non-nil if the src block being executed is the user's run.
Nil for the runs devops.el makes itself, under `devops-with-sync': a
reference, tangling, a drift check.  Meaningful in
`org-babel-after-execute-hook'."
  (not devops--inhibit-async))

(defun devops--parse-target-keyword (value)
  "Parse a #+TARGET VALUE into (TAG . TARGET).
VALUE is \"TAG TARGET\", like org's #+LINK, or the older \"TARGET (TAG)\".
TARGET is a directory or a TRAMP prefix."
  (let ((target "\\([^ ]+\\)"))
    (cond
     ((string-match (concat "\\`" target " +(\\([^)]+\\))\\'") value)
      (cons (match-string 2 value) (match-string 1 value)))
     ((string-match (concat "\\`\\([[:alnum:]_@#%]+\\) +" target "\\'") value)
      (cons (match-string 1 value) (match-string 2 value))))))

(defun devops--org-keywords (key)
  "Return all values for keyword KEY as a list."
  (cdr (assoc key (org-collect-keywords (list key)))))

(defun devops-target-tag-alist ()
  "Return alist of (TAG . TARGET) from #+TARGET keywords in current buffer."
  (delq nil (mapcar #'devops--parse-target-keyword
                    (devops--org-keywords "TARGET"))))

(defun devops--resolve-target-for-tag (tag)
  "Look up TAG in #+TARGET keywords, return target name or nil."
  (cdr (assoc tag (devops-target-tag-alist))))

(defun devops-heading-targets ()
  "Return list of (TAG . TARGET) for all matching tags on current heading.
Searches heading's tags against all #+TARGET keywords.  Never prompts;
`devops--heading-target' is the one that asks the user to choose."
  (let ((tags (org-get-tags nil nil)))
    (delq nil
          (mapcar (lambda (tag)
                    (when-let* ((target (devops--resolve-target-for-tag tag)))
                      (cons tag target)))
                  tags))))

(defun devops--heading-target ()
  "Return the (TAG . TARGET) in effect for the current heading, or nil.
If more than one of the heading's tags names a target, use
`completing-read', allowing the user to select one."
  (let ((matches (devops-heading-targets)))
    (cond
     ((null matches)
      nil)
     ((= 1 (length matches))
      (car matches))
     (t
      (let* ((options (mapcar (lambda (pair)
                                (cons (format "%s: %s" (car pair) (cdr pair))
                                      pair))
                              matches))
             (selected (completing-read "Choose target: " (mapcar #'car options) nil t)))
        (cdr (assoc selected options)))))))

(defun devops--heading-target-dir ()
  "Return :dir from the current heading's tags and #+TARGET mappings.
If there is more than one target, use `completing-read', allowing the
user to select one."
  (cdr (devops--heading-target)))

(defun devops-set-header-args-from-tags ()
  "Set :header-args: :dir from the current heading's tag and #+TARGET mappings."
  (interactive)
  (let ((dir (devops--heading-target-dir)))
    (org-entry-put nil "header-args" (format ":dir %s" dir))))

(defconst devops--target-none-values '(nil "nil" "none")
  "Values of a :target header argument that mean \"no target\".
Org reads a header value as a string, so a block written `:target nil'
arrives as \"nil\".  A genuine nil is accepted too, for params passed to
`org-babel-execute-src-block' from Lisp.")

(defun devops--block-info (info)
  "Return the src block info for the block being executed.
INFO is the info given to `org-babel-execute-src-block', or nil when
point is on the block."
  (or info
      (and (derived-mode-p 'org-mode)
           (org-babel-get-src-block-info 'no-eval))))

(defun devops--block-params (info)
  "Return the header arguments of the src block being executed.
INFO is as in `devops--block-info'."
  (nth 2 (devops--block-info info)))

(defun devops--header-cell (key params block-params)
  "Return the (KEY . VALUE) header argument in effect, or nil.
PARAMS, the caller's overrides, win over BLOCK-PARAMS, the block's own."
  (or (assq key params)
      (assq key block-params)))

(defun devops--target-opted-out-p (params block-params)
  "Return non-nil if a :target header opts the block out of its heading's target.
PARAMS and BLOCK-PARAMS are as in `devops--header-cell'.  Signal an error
for any value other than those in `devops--target-none-values'."
  (when-let* ((cell (devops--header-cell :target params block-params)))
    (or (member (cdr cell) devops--target-none-values)
        (user-error "Unknown :target value %S (expected nil)" (cdr cell)))))

(defun devops--session-name (target &optional slot)
  "Return the name of session SLOT in the pool for TARGET.
SLOT counts from 1, the default.  Slot 1 is \"devops:TARGET\" and slot N
adds \"<N>\", the way Emacs names a second buffer."
  (format "devops:%s%s"
          (if (tramp-tramp-file-p target)
              target
            (file-name-as-directory (expand-file-name target)))
          (if (and slot (> slot 1)) (format "<%d>" slot) "")))

(defun devops--async-marker (kind id)
  "Return a regexp for ob-comint's KIND marker of the async run ID.
KIND is \"start\" or \"end\", and ID a regexp."
  (format "ob_comint_async_[a-z]+_%s_%s" kind id))

(defun devops--session-busy-p (name)
  "Non-nil when the session NAME is still running an async block.
ob-comint brackets each run with a start and an end marker.  A marker
shows up quoted in the input sent to the session, and bare once the run
prints it, so a run is over when its end marker shows up bare.  Only the
latest run counts: a block is never sent to a busy session."
  (when-let* ((buf (get-buffer name))
              ((comint-check-proc buf)))
    (with-current-buffer buf
      (save-excursion
        (goto-char (point-max))
        (when (re-search-backward
               (devops--async-marker "start" "\\([-0-9a-f]+\\)") nil t)
          (not (re-search-forward
                (concat (devops--async-marker
                         "end" (regexp-quote (match-string-no-properties 1)))
                        "\\(?:[^']\\|$\\)")
                nil t)))))))

(defun devops--pool-session (target)
  "Return the name of an idle session in the pool for TARGET.
Slots are tried in order.  Signal a `user-error' when all
`devops-session-pool-size' of them are busy."
  (or (cl-loop for slot from 1 to devops-session-pool-size
               for name = (devops--session-name target slot)
               unless (devops--session-busy-p name) return name)
      (user-error "All %d sessions for %s are busy; wait for one, \
or give the block its own :session"
                  devops-session-pool-size target)))

(defun devops--pool-buffers (target)
  "Return the live session buffers in the pool for TARGET, by slot."
  (let ((re (concat "\\`" (regexp-quote (devops--session-name target))
                    "\\(?:<[0-9]+>\\)?\\'")))
    (sort (seq-filter (lambda (buf) (string-match-p re (buffer-name buf)))
                      (buffer-list))
          (lambda (a b) (string-version-lessp (buffer-name a) (buffer-name b))))))

(defun devops-target-sessions (target)
  "Return the names of the sessions a block on TARGET may have run in.
The live sessions in TARGET's pool, by slot; with none live, the name
the first would have.  Nothing is started."
  (or (mapcar #'buffer-name (devops--pool-buffers target))
      (list (devops--session-name target))))

(declare-function devops--lob-own-header-args "devops-lob" (name))

(defun devops--call-line-p ()
  "Non-nil when point is on a `#+call:' line or an inline call."
  (and (derived-mode-p 'org-mode)
       (memq (org-element-type (org-element-context))
             '(babel-call inline-babel-call))))

(defun devops--call-user-header-args (lang)
  "Return the header arguments decided for the call at point, or nil.
That is the call's own, those its heading sets for LANG, and those of
the block it calls: a named block in this buffer, or else a tool from
the heading's :TOOLS:.  Org's defaults are left out, and so is a block
of the global library: Org keeps that merged with the defaults."
  (let* ((datum (org-element-context))
         (name (org-element-property :call datum))
         (pos (and name (org-babel-find-named-block name))))
    (append
     (org-babel-parse-header-arguments
      (or (org-element-property :inside-header datum) "") 'no-eval)
     (org-babel-parse-header-arguments
      (or (org-element-property :end-header datum) "") 'no-eval)
     (apply #'append (org-babel-params-from-properties lang 'no-eval))
     (cond
      (pos (save-excursion
             (goto-char pos)
             (devops--user-header-args
              (car (org-babel-get-src-block-info 'no-eval)))))
      ((and name (bound-and-true-p devops-lob-mode))
       (devops--lob-own-header-args name))))))

(defun devops--user-header-args (lang)
  "Return the header arguments written on the src block at point.
On a `#+call:' line, those the call line and its block write.
Org's defaults, global and for language LANG, are left out."
  (if (devops--call-line-p)
      (devops--call-user-header-args lang)
    (let* ((sym (and lang (intern-soft
                           (concat "org-babel-default-header-args:" lang))))
           (lang-default (and sym (boundp sym) sym)))
      (cl-progv (cons 'org-babel-default-header-args
                      (and lang-default (list lang-default)))
          nil
        (and (derived-mode-p 'org-mode)
             (nth 2 (org-babel-get-src-block-info 'no-eval)))))))

(defun devops--session-declared-p (params block-params lang)
  "Non-nil when the block, not org, decided its `:session'.
PARAMS are the merged header arguments, BLOCK-PARAMS the block's own and
LANG its language."
  (let ((cell (devops--header-cell :session params block-params)))
    (and cell
         (or (not (equal (cdr cell) "none"))
             (assq :session params)
             (let ((own (devops--user-header-args lang)))
               ;; No headers at all means no block was found to read, except
               ;; on a call line: there it means nobody wrote any.
               (or (and (null own) (not (devops--call-line-p)))
                   (assq :session own)))))))

(defun devops--result-params (params)
  "Return the list of result parameters in PARAMS, or nil."
  (or (cdr (assq :result-params params))
      (when-let* ((results (cdr (assq :results params))))
        (split-string results))))

(defun devops--shell-value-p (lang params block-params)
  "Non-nil when a shell block's result is its exit status.
LANG is the block's language; PARAMS and BLOCK-PARAMS are as in
`devops--header-cell'."
  (when (member lang '("sh" "bash" "shell"))
    (let ((result-params
           (or (devops--result-params params)
               (devops--result-params block-params))))
      (or (member "value" result-params)
          (and (equal '("replace") result-params)
               (not (bound-and-true-p
                     org-babel-shell-results-defaults-to-output)))))))

(defun devops--async-session-cells (params block-params lang target)
  "Return the :session and :async header cells to inject, or nil.
PARAMS, BLOCK-PARAMS and LANG are as in `devops--session-declared-p';
TARGET is the heading's target."
  (when (and devops-enable-session-async
             (not devops--inhibit-async)
             (member lang devops-async-session-languages)
             (not (devops--shell-value-p lang params block-params)))
    (let* ((declared (devops--session-declared-p params block-params lang))
           (session (cdr (devops--header-cell :session params block-params))))
      (unless (and declared (equal session "none"))
        (append
         (unless declared
           (list (cons :session (devops--pool-session target))))
         (unless (devops--header-cell :async params block-params)
           (list (cons :async "yes"))))))))

(defvar devops--block-target nil
  "The (TAG . TARGET) of the src block being executed, or nil.
Bound by `devops--execute-on-target' for the run, so that
`org-babel-after-execute-hook' knows where the block ran.  Looking
the target up there again could prompt for it a second time.")

(defvar devops-block-session nil
  "The name of the session the src block being executed was sent to.
For `org-babel-after-execute-hook', and for a package that logs runs.
Bound by `devops--execute-on-target' for the run, alongside
`devops--block-target': a pool has several sessions, and only the
injected header says which one the block got.  For a block run with no
session, the target's first.")

(defun devops--execution-target (args)
  "Return the (TAG . TARGET) a run of `org-babel-execute-src-block' gets.
ARGS is its whole argument list.  Nil when the block opted out with
`:target nil' or names its own `:dir', or its heading has no target."
  (let* ((params (nth 2 args))
         (block-params (nth 2 (devops--block-info (nth 1 args)))))
    (unless (or (devops--target-opted-out-p params block-params)
                (devops--header-cell :dir params block-params))
      (devops--heading-target))))

(defun devops--inject-header-args (args pair)
  "Return ARGS, for `org-babel-execute-src-block', set to run on PAIR.
PAIR is the (TAG . TARGET) from `devops--execution-target', or nil to
leave ARGS alone.  Only PARAMS, the third argument, is rewritten: :dir
is the target, and :session and :async are injected as decision 2 says."
  (if (not pair)
      args
    (let* ((info (nth 1 args))
           (params (nth 2 args))
           (block-info (devops--block-info info))
           (block-params (nth 2 block-info))
           (params
            ;; Ours first: within one alist `org-babel-merge-params'
            ;; lets a later pair overwrite an earlier one, so an
            ;; explicit PARAMS from the caller still wins.
            (append (cons (cons :dir (cdr pair))
                          (devops--async-session-cells
                           params block-params (nth 0 block-info)
                           (cdr pair)))
                    params))
           ;; Called with fewer than three arguments -- the interactive
           ;; case passes none -- PARAMS still needs a slot to land in.
           ;; Pad, never truncate: an argument org adds later travels on
           ;; untouched.
           (args (append args (make-list (max 0 (- 3 (length args))) nil))))
      (append (list (nth 0 args) (nth 1 args) params) (nthcdr 3 args)))))

(defun devops--execute-on-target (fn &rest args)
  "Advise `org-babel-execute-src-block' (FN with ARGS) to run on the target.
The heading's #+TARGET is resolved once, injected by
`devops--inject-header-args', and bound to `devops--block-target' for
the run, with the session it gets bound to `devops-block-session'."
  (let* ((devops--block-target (devops--execution-target args))
         (args (devops--inject-header-args args devops--block-target))
         (devops-block-session
          (when-let* ((pair devops--block-target))
            (let ((session (cdr (assq :session (nth 2 args)))))
              (if (and session (not (equal session "none")))
                  session
                (devops--session-name (cdr pair)))))))
    (apply fn args)))

(defun devops--detach-stdin (args)
  "Filter the arguments of `org-babel-sh-evaluate', ARGS.
The body of a block that runs async in a target's session is wrapped so
that its commands read their standard input from /dev/null.

ob-comint types the body into the session and, after it, an echo of the
marker that ends the run.  A command that reads its standard input, as
`podman compose run' and `ssh' do, takes that echo as its input.  The
marker is then never printed: the result never arrives, and the session
stays busy.  The braces group, they do not fork, so a `cd' or an
`export' in the body still holds for the lines after it.  A password
prompt reads the terminal, not standard input, and still works."
  (pcase-let ((`(,session ,body ,params . ,rest) args))
    (if (and devops--block-target
             session
             (stringp body)
             (org-babel-comint-use-async params))
        `(,session
          ;; `:' so that a body of comments alone is no syntax error
          ,(concat "{ :\n" (org-trim body) "\n} </dev/null")
          ,params ,@rest)
      args)))

(defvar devops--async-call-pos nil
  "Position of the `#+call:' line whose async result is being inserted.
Set by `devops--find-call-for-async' when it finds the line.")

(defun devops--find-call-for-async (fn uuid-or-tmpfile)
  "Advise `org-babel-comint-async--find-src' (FN, UUID-OR-TMPFILE).
Org looks for the owner of an async result among src blocks only.  When
it finds none, accept a `#+call:' line whose result holds the UUID, and
leave point on it."
  (or (funcall fn uuid-or-tmpfile)
      (progn
        (setq devops--async-call-pos nil)
        (goto-char (point-min))
        (when (search-forward uuid-or-tmpfile nil t)
          (let ((uuid-pos (point))
                (case-fold-search t))
            (when (and (re-search-backward "^[ \t]*#\\+call:" nil t)
                       (eq (org-element-type (org-element-context))
                           'babel-call))
              (let ((call (point))
                    (result (org-babel-where-is-src-block-result)))
                (when result
                  (save-excursion
                    (goto-char result)
                    (let ((el (org-element-context)))
                      (when (and (>= uuid-pos (org-element-property :begin el))
                                 (< uuid-pos (org-element-property :end el)))
                        (setq devops--async-call-pos call))))
                  (when devops--async-call-pos
                    (goto-char call)
                    t)))))))))

(defun devops--call-info-at-point (fn &rest args)
  "Advise `org-babel-get-src-block-info' (FN, ARGS) for an async call result.
On the `#+call:' line `devops--find-call-for-async' found, return the
call's info, so that Org can insert the result.  A library block's info
has no `:result-params', since Org works those out when a block is run;
without them the result would be added above the placeholder instead of
replacing it."
  (or (apply fn args)
      (and devops--async-call-pos
           (= (point) devops--async-call-pos)
           (when-let* ((info (org-babel-lob-get-info)))
             (let* ((params (nth 2 info))
                    (results (cdr (assq :results params))))
               (unless (or (assq :result-params params)
                           (not (stringp results)))
                 (setf (nth 2 info)
                       (cons (cons :result-params (split-string results))
                             params)))
               info)))))

(defun devops--resolve-ref-sync (fn &rest args)
  "Run `org-babel-ref-resolve' (FN with ARGS) under `devops-with-sync'."
  (devops-with-sync
    (apply fn args)))


;;; Command hook

(defvar devops-command-functions nil
  "Functions called after a tangle or a drift check runs.
That is `devops-tangle' or `devops-drift', or one of their
noninteractive forms: `devops-tangle-at', `devops-tangle-headline',
`devops-tangle-custom-id', `devops-tangle-all', and the same for drift.
Each is called with EVENT, \"tangle\" or \"drift\"; ALL, the command's
prefix argument, t for the -all forms; VALUE, what it computed; and
ERROR, the error it signaled, or nil.  VALUE is nil after an error.  For
\"tangle\" it is a list of (TAG TARGET N), N the number of files tangled
to TARGET, as `devops-tangle-headline' returns it.  For \"drift\" it is
one alist per file, as `devops-drift-all' returns it.  They run in the
command's buffer, with point on the heading it ran on.  After an ERROR
the command signals it again.")

(defun devops--run-command (event all fn &optional public)
  "Call FN, the work of command EVENT, then `devops-command-functions'.
ALL is the command's prefix argument.  PUBLIC, when given, turns FN's
value into the VALUE the functions get, and is called only when there
are any.  Return FN's value."
  (if (not devops-command-functions)
      (funcall fn)
    (let ((value (condition-case err
                     (save-excursion (funcall fn))
                   (error
                    (run-hook-with-args 'devops-command-functions
                                        event all nil err)
                    (signal (car err) (cdr err))))))
      (run-hook-with-args 'devops-command-functions event all
                          (if public (funcall public value) value) nil)
      value)))

;;;###autoload
(define-minor-mode devops-mode
  "Make org-babel blocks run on their heading's #+TARGET."
  :global t
  :group 'devops
  (if devops-mode
      (progn
        (advice-add 'org-babel-execute-src-block :around
                    #'devops--execute-on-target)
        (advice-add 'org-babel-ref-resolve :around
                    #'devops--resolve-ref-sync)
        (advice-add 'org-babel-sh-evaluate :filter-args
                    #'devops--detach-stdin)
        (advice-add 'org-babel-comint-async--find-src :around
                    #'devops--find-call-for-async)
        (advice-add 'org-babel-get-src-block-info :around
                    #'devops--call-info-at-point))
    (advice-remove 'org-babel-execute-src-block #'devops--execute-on-target)
    (advice-remove 'org-babel-sh-evaluate #'devops--detach-stdin)
    (advice-remove 'org-babel-comint-async--find-src
                   #'devops--find-call-for-async)
    (advice-remove 'org-babel-get-src-block-info #'devops--call-info-at-point)
    (advice-remove 'org-babel-ref-resolve #'devops--resolve-ref-sync)))

(defun devops--heading-sessions ()
  "Return (NAME . BUFFERS) for the current heading's target.
NAME is the first session's name, and BUFFERS the live sessions in the
pool.  Signal a `user-error' if no tag on the heading names a target."
  (let ((pair (or (devops--heading-target)
                  (user-error "No #+TARGET match for tags on current heading"))))
    (cons (devops--session-name (cdr pair))
          (devops--pool-buffers (cdr pair)))))

;;;###autoload
(defun devops-goto-session ()
  "Pop to a session buffer for the current heading's target.
When the target has several, read which one, offering a busy one first."
  (interactive)
  (pcase-let* ((`(,name . ,bufs) (devops--heading-sessions))
               (names (mapcar #'buffer-name bufs)))
    (pop-to-buffer
     (cond ((null bufs)
            (user-error "No session %s yet; run a block under this heading"
                        name))
           ((cdr bufs)
            (completing-read "Session: " names nil t nil nil
                             (or (seq-find #'devops--session-busy-p names)
                                 (car names))))
           (t (car bufs))))))

;;;###autoload
(defun devops-restart-session ()
  "Kill every session buffer for the current heading's target."
  (interactive)
  (pcase-let ((`(,name . ,bufs) (devops--heading-sessions)))
    (if (not bufs)
        (message "No session %s" name)
      ;; A live comint process would otherwise ask for confirmation, which
      ;; is the whole point of the command.
      (let ((kill-buffer-query-functions nil))
        (mapc #'kill-buffer bufs))
      (message "Killed %s" (mapconcat #'buffer-name bufs ", ")))))

(defun devops--split-target (target)
  "Split TARGET into a (PREFIX . ROOT) cons."
  (if (tramp-tramp-file-p target)
      (let ((root (tramp-file-name-localname (tramp-dissect-file-name target))))
        (cons (substring target 0 (- (length target) (length root))) root))
    (cons "" target)))

(defun devops--join-target (target path)
  "Join TARGET onto a :tangle PATH, reading PATH as its machine would.
TARGET is a #+TARGET value: a TRAMP prefix, a directory, or both."
  (let* ((split (devops--split-target target))
         (prefix (car split))
         (root (cdr split))
         (path (if (string-prefix-p "./" path) (substring path 2) path)))
    (cond
     ((or (string-prefix-p "/" path)
          (string-prefix-p "~" path))
      (concat prefix path))
     ((or (string= "" root)
          (string-suffix-p "/" root))
      (concat prefix root path))
     (t
      (concat prefix root "/" path)))))

(defvar devops--tangle-redirect nil
  "Function deciding where `org-babel-tangle' writes each block, or nil.")

(defun devops--relink (link from to)
  "Make LINK, relative to directory FROM, relative to directory TO.
LINK is the `:comments link' target org stored for a block."
  (if (and link (string-match "\\`file:\\(.*?\\)\\(::.*\\)?\\'" link))
      (let ((path (match-string 1 link))
            (search (or (match-string 2 link) "")))
        (if (file-name-absolute-p path)
            link
          (concat "file:"
                  (file-relative-name (expand-file-name path from) to)
                  search)))
    link))

(defun devops--redirect-tangle-plan (plan)
  "Send each block in PLAN to the file chosen by `devops--tangle-redirect'.
PLAN is what `org-babel-tangle-collect-blocks' returns: a list of
\(FILE (LANG . SPEC) ...) that `org-babel-tangle' then writes out, one
FILE at a time.

A redirect may also return (FILE . AS-IF): the block is written to FILE
as though it were AS-IF, which only matters to a `:comments link'.  A
drift check uses this to tangle a stand-in copy whose link reads exactly
as the deployed file's does."
  (if (not devops--tangle-redirect)
      plan
    (let (out)
      (dolist (group plan)
        (dolist (block (cdr group))
          (let* ((spec (copy-sequence (cdr block)))
                 (params (nth 4 spec))
                 (path (cdr (assq :tangle params)))
                 (dest (funcall devops--tangle-redirect
                                path params (car group)))
                 (file (if (consp dest) (car dest) dest))
                 (as-if (if (consp dest) (cdr dest) dest)))
            (when file
              ;; Org made the link relative to where the block was headed,
              ;; the directory of PATH read from here.
              (setf (nth 2 spec)
                    (devops--relink (nth 2 spec)
                                    (file-name-directory (expand-file-name path))
                                    (file-name-directory as-if)))
              (let ((cell (assoc file out)))
                (unless cell
                  (push (setq cell (list file)) out))
                (push (cons (car block) spec) (cdr cell)))))))
      (mapcar (lambda (cell) (cons (car cell) (nreverse (cdr cell))))
              (nreverse out)))))

(defun devops--tangle-subtree (source-buf heading-pos redirect)
  "Tangle the subtree at HEADING-POS in SOURCE-BUF, sending blocks by REDIRECT.
REDIRECT is bound as `devops--tangle-redirect' for the duration.  Return
the files `org-babel-tangle' wrote."
  (with-current-buffer source-buf
    (let ((org-babel-pre-tangle-hook
           (remq 'save-buffer org-babel-pre-tangle-hook))
          (devops--tangle-redirect redirect)
          (tangle (lambda ()
                    (org-with-wide-buffer
                     (goto-char heading-pos)
                     (org-narrow-to-subtree)
                     (org-babel-tangle)))))
      (advice-add 'org-babel-tangle-collect-blocks
                  :filter-return #'devops--redirect-tangle-plan)
      (unwind-protect
          (if (org-base-buffer-file-name)
              (funcall tangle)
            (let ((buffer-file-name
                   (make-temp-name (expand-file-name "devops-unsaved-"))))
              (funcall tangle)))
        (advice-remove 'org-babel-tangle-collect-blocks
                       #'devops--redirect-tangle-plan)))))

(defun devops--tangle-destination (target path params file)
  "Return the file a block with :tangle PATH is written to on TARGET.

FILE stands when there is no path to retarget: for `:tangle yes', which
names a file after the org file; for a PATH that already names its
machine; and for a block that opted out with `:target nil', since the
target is off for tangling exactly as it is for execution."
  (if (or (string= path "yes")
          (tramp-tramp-file-p path)
          (devops--target-opted-out-p nil params))
      file
    (devops--join-target target path)))

(defun devops--expand-target (source-buf target)
  "Return TARGET, a directory or TRAMP prefix, as SOURCE-BUF reads it.
A local directory is expanded against SOURCE-BUF's `default-directory'."
  (if (tramp-tramp-file-p target)
      target
    (expand-file-name
     target (buffer-local-value 'default-directory source-buf))))

(defun devops--tangle-heading (source-buf heading-pos target)
  "Tangle subtree at HEADING-POS from SOURCE-BUF to TARGET.
Return the number of files tangled, or nil."
  (let* ((target (devops--expand-target source-buf target))
         (files (devops--tangle-subtree
                 source-buf heading-pos
                 (lambda (path params file)
                   (devops--tangle-destination target path params file)))))
    (when files (length files))))

(defun devops--tangle-spec (&optional arg)
  "Return a tangle plan for the current buffer.
Each entry is a plist (:tag TAG :target TARGET :heading-pos POS).

With prefix ARG non-nil, include all target-tagged headings."
  (if arg
      (let (specs)
        (org-map-entries
         (lambda ()
           (dolist (pair (let ((parent-tags (save-excursion
                                              (and (org-up-heading-safe)
                                                   (org-get-tags)))))
                           (seq-remove (lambda (pair)
                                         (member (car pair) parent-tags))
                                       (devops-heading-targets))))
             (push (list :tag (car pair)
                         :target (cdr pair)
                         :heading-pos (point))
                   specs))))
        (nreverse specs))
    (let ((pairs (devops-heading-targets)))
      (unless pairs
        (user-error "No #+TARGET match for tags on current heading"))
      (let ((pos (save-excursion (org-back-to-heading t) (point))))
        (mapcar (lambda (pair)
                  (list :tag (car pair)
                        :target (cdr pair)
                        :heading-pos pos))
                pairs)))))

(defun devops--tangle-spec-execute (source-buf spec)
  "Tangle each entry of SPEC from SOURCE-BUF.
SPEC is a list of plists as built by `devops--tangle-spec'.  Return a list
of (TAG TARGET N) results.  Free of interaction and messaging, so it can be
driven noninteractively (e.g. from a pod or a test).

Runs under `devops-with-sync': a noweb reference that executes a block
must resolve to the block's output, and under `:async' it would resolve
to a UUID placeholder — which is then what gets written to the file on
the server."
  (devops-with-sync
    (let ((results nil))
      (dolist (entry spec)
        (let* ((tag (plist-get entry :tag))
               (target (plist-get entry :target))
               (heading-pos (plist-get entry :heading-pos))
               (n (devops--tangle-heading source-buf heading-pos target)))
          (when n
            (push (list tag target n) results))))
      (nreverse results))))

(defun devops--tangle-report (results)
  "Format RESULTS from `devops--tangle-spec-execute' as a status string."
  (if results
      (mapconcat
       (lambda (r)
         (format "Tangled %d file(s) to %s (%s)"
                 (nth 2 r) (nth 0 r) (nth 1 r)))
       results "; ")
    "No files tangled"))

;;;###autoload
(defun devops-tangle (&optional arg)
  "Tangle current heading's source blocks to remote target(s).
Resolves the heading's target tag to a TRAMP path and has
`org-babel-tangle' write each block's :tangle path there.

With prefix ARG, tangle all headings in the buffer that have
target tags."
  (interactive "P")
  (message "%s"
           (devops--tangle-report
            (devops--run-command
             "tangle" arg
             (lambda ()
               (devops--tangle-spec-execute
                (current-buffer) (devops--tangle-spec arg)))))))

(defun devops-tangle-at (source-buf pos)
  "Tangle the heading at POS in SOURCE-BUF, noninteractively.
Tangle it exactly as `devops-tangle' would with point at POS, and run
`devops-command-functions' as it does.  Return a list of (TAG TARGET N)
results.  SOURCE-BUF must be an `org-mode' buffer."
  (with-current-buffer source-buf
    (save-excursion
      (goto-char pos)
      (devops--run-command
       "tangle" nil
       (lambda ()
         (devops--tangle-spec-execute source-buf (devops--tangle-spec nil)))))))

(defun devops-tangle-headline (source-buf headline)
  "Tangle the subtree titled HEADLINE in SOURCE-BUF, noninteractively.
Locate HEADLINE with `org-find-exact-headline-in-buffer', then tangle it
as `devops-tangle-at' does.  Return a list of (TAG TARGET N) results.
SOURCE-BUF must be an `org-mode' buffer.

Surrounding whitespace in HEADLINE is ignored, so a selector taken straight
from a `:results output' block (which carries a trailing newline) still
matches."
  (with-current-buffer source-buf
    (let ((pos (org-find-exact-headline-in-buffer (string-trim headline) nil t)))
      (unless pos (error "No heading titled %S" headline))
      (devops-tangle-at source-buf pos))))

(defun devops-tangle-custom-id (source-buf custom-id)
  "Tangle the subtree whose CUSTOM_ID property is CUSTOM-ID, in SOURCE-BUF.
Locate it with `org-find-property', then tangle it as `devops-tangle-at'
does.  Return a list of (TAG TARGET N) results.  SOURCE-BUF must be an
`org-mode' buffer.

Surrounding whitespace in CUSTOM-ID is ignored, so a selector taken straight
from a `:results output' block (which carries a trailing newline) still
matches."
  (with-current-buffer source-buf
    (let ((pos (org-find-property "CUSTOM_ID" (string-trim custom-id))))
      (unless pos (error "No heading with CUSTOM_ID %S" custom-id))
      (devops-tangle-at source-buf pos))))

(defun devops-tangle-all (source-buf)
  "Tangle every target-tagged heading in SOURCE-BUF, noninteractively.
Return a list of (TAG TARGET N) results, like `devops-tangle' with a prefix
argument, and run `devops-command-functions' as it does.  SOURCE-BUF must
be an `org-mode' buffer."
  (with-current-buffer source-buf
    (devops--run-command
     "tangle" t
     (lambda ()
       (devops--tangle-spec-execute source-buf (devops--tangle-spec t))))))

(defun devops--tangle-plan-heading (source-buf heading-pos tag target)
  "Return the plan entries for tangling HEADING-POS in SOURCE-BUF to TARGET.
TAG is TARGET's tag.  The blocks are those `org-babel-tangle-collect-blocks'
collects in the subtree, read with `no-eval'."
  (let* ((target (devops--expand-target source-buf target))
         (buffer-fn (or (org-base-buffer-file-name)
                        (expand-file-name (buffer-name))))
         (entries nil))
    (org-with-wide-buffer
     (goto-char heading-pos)
     (org-narrow-to-subtree)
     (org-babel-map-src-blocks nil
       (unless (or (org-in-commented-heading-p)
                   (org-in-archived-heading-p))
         (let* ((info (org-babel-get-src-block-info 'no-eval))
                (lang (nth 0 info))
                (params (nth 2 info))
                (path (cdr (assq :tangle params))))
           (unless (or (string= path "no")
                       (and (not lang) (string= path "yes")))
             (push (list (cons :tag tag)
                         (cons :target target)
                         (cons :heading (org-get-heading t t t t))
                         (cons :path path)
                         (cons :file
                               (devops--tangle-destination
                                target path params
                                ;; Expanding a TRAMP path may connect
                                ;; to resolve its `~'; it names its
                                ;; file already.
                                (if (tramp-tramp-file-p path)
                                    path
                                  (org-babel-effective-tangled-filename
                                   buffer-fn lang path)))))
                   entries))))))
    (nreverse entries)))

(defun devops-tangle-plan (source-buf &optional pos)
  "Return what tangling the heading at POS in SOURCE-BUF would write.
With POS nil, cover every target-tagged heading, as `devops-tangle-all'
does.  Return one alist per block and target, keyed :tag :target
:heading :path :file: the target's tag and its target, the block's
heading, its :tangle path, and the file it lands in on that target.

Nothing runs: header arguments are read with `no-eval' and no noweb
reference is expanded."
  (with-current-buffer source-buf
    (save-excursion
      (when pos (goto-char pos))
      (mapcan (lambda (entry)
                (devops--tangle-plan-heading
                 source-buf (plist-get entry :heading-pos)
                 (plist-get entry :tag) (plist-get entry :target)))
              (devops--tangle-spec (null pos))))))

(defun devops--tangle-paths ()
  "Return a list of file paths expanded with each target.
A block that opted out with `:target nil' names one local file, resolved
like any other path in this buffer, rather than one file per target."
  (let* ((params (nth 2 (org-babel-get-src-block-info)))
         (path (cdr (assq :tangle params))))
    (cond
     ((or (not path)
          (member path '("no" "yes"))
          (tramp-tramp-file-p path))
      nil)
     ((devops--target-opted-out-p nil params)
      (list (expand-file-name path)))
     (t
      (mapcar (lambda (entry)
                (let ((target (plist-get entry :target)))
                  (devops--join-target target path)))
              (devops--tangle-spec))))))

(defun devops-visit-file (&optional arg)
  "Visit the file the source code block at point tangles to.
If the block tangles to several files, prompt for one; with prefix
ARG, visit it in another window."
  (interactive "P")
  (let ((paths (devops--tangle-paths)))
    (cond
     ((= 1 (length paths))
      (find-file (car paths)))
     ((> (length paths) 1)
      (let ((chosen-file (completing-read "Visit: " paths nil t)))
        (if arg
            (find-file-other-window chosen-file)
          (find-file chosen-file))))
     (t
      (message "No tangle paths found.")))))

(defun devops--url-p (target)
  "Non-nil if TARGET is a URL such as https://host/ rather than a file."
  (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*://" target))

(defun devops--target-link-destination (target path)
  "Return where a target: link to PATH under TARGET points.
TARGET is a resolved #+TARGET value.  A URL gets PATH appended after a
single slash; anything else is joined as `:tangle' paths are."
  (cond
   ((string-empty-p path) target)
   ((devops--url-p target)
    (concat (string-trim-right target "/") "/" (string-trim-left path "/")))
   (t (devops--join-target target path))))

(defun devops--target-link-resolve (link)
  "Resolve LINK, the part of a target: link after the colon.
LINK is TAG or TAG:PATH, TAG being a tag in a #+TARGET keyword of the
current buffer."
  (let* ((sep (string-search ":" link))
         (tag (substring link 0 sep))
         (path (if sep (substring link (1+ sep)) ""))
         (target (or (devops--resolve-target-for-tag tag)
                     (user-error "No #+TARGET for tag %s" tag))))
    (devops--target-link-destination target path)))

(defun devops--target-link-follow (link _arg)
  "Open LINK, a target: link, in a browser if a URL or else as a file."
  (let ((dest (devops--target-link-resolve link)))
    (if (devops--url-p dest)
        (browse-url dest)
      (find-file dest))))

(defun devops--target-link-complete ()
  "Read a target: link, a #+TARGET tag then a path under it."
  (let ((tag (completing-read "Target: " (devops-target-tag-alist) nil t)))
    (concat "target:" tag ":" (read-string (format "Path under %s: " tag)))))

(org-link-set-parameters "target"
                         :follow #'devops--target-link-follow
                         :complete #'devops--target-link-complete)

(defun devops--ghostty-command (dir &optional env-vars)
  "Return a ghostty command line opening a shell in DIR.
DIR may be remote, in which case ghostty runs ssh to its host.  ENV-VARS
is an alist of (NAME . VALUE) exported in that shell."
  (let ((env-exports (when env-vars
                       (mapconcat
                        (lambda (pair)
                          (format "export %s=%s"
                                  (car pair)
                                  (shell-quote-argument
                                   (format "%s" (cdr pair)))))
                        env-vars
                        " && "))))
    (if (file-remote-p dir)
        (let* ((shell "$SHELL")
               (tramp-vec (tramp-dissect-file-name dir))
               (user (tramp-file-name-user tramp-vec))
               (host (tramp-file-name-host tramp-vec))
               (remote-dir (tramp-file-name-localname tramp-vec))
               (ssh-target (if user (concat user "@" host) host))
               (remote-cmd (string-join
                            (delq nil
                                  (list
                                   (concat "cd " (shell-quote-argument remote-dir))
                                   env-exports
                                   shell))
                            " && ")))
          `("ghostty" "-e" "ssh" "-t" ,ssh-target ,remote-cmd))
      (if env-exports
          `("ghostty" ,(concat "--working-directory=" dir) "-e" "bash" "-c" ,(concat env-exports " && exec $SHELL"))
        `("ghostty" ,(concat "--working-directory=" dir))))))

(defvar ghostel-buffer-name)
(defvar ghostel-environment)
(declare-function ghostel "ghostel" (&optional arg))
(declare-function ghostel-paste-string "ghostel" (string))
(declare-function ghostel-send-key "ghostel" (key-name &optional mods))
(declare-function ghostel-alt-screen-p "ghostel" ())
(declare-function ghostel-command-running-p "ghostel" ())
(declare-function ghostel--copy-all-text "ghostel-module" (term))
(defvar ghostel--term)

(defun devops--ghostel-buffer-name (dir)
  "Return the name of the ghostel terminal for DIR, one per target."
  (format "*ghostel %s*" (abbreviate-file-name dir)))

(defun devops--ghostel-environment (env-vars)
  "Return ENV-VARS, an alist of (NAME . VALUE), as `ghostel-environment'."
  (mapcar (lambda (pair) (format "%s=%s" (car pair) (cdr pair)))
          env-vars))

(defun devops--terminal-input (env-vars body)
  "Return the text to paste at a shell prompt, or nil.
ENV-VARS, an alist of (NAME . VALUE), become `export' lines ahead of
BODY, which may be nil."
  (let ((lines (append (mapcar (lambda (pair)
                                 (format "export %s=%s" (car pair)
                                         (shell-quote-argument
                                          (format "%s" (cdr pair)))))
                               env-vars)
                       (and body (list body)))))
    (and lines (string-join lines "\n"))))

(defun devops--ghostel-terminal (dir env-vars)
  "Pop to the ghostel terminal for DIR, starting it when needed.
Return (BUFFER . OPEN), OPEN non-nil when the terminal was already
open.  A new terminal starts with ENV-VARS, an alist of (NAME . VALUE),
in its environment; one already open is left as it is."
  (unless (require 'ghostel nil t)
    (user-error "Package ghostel is not installed"))
  (let* ((default-directory (file-name-as-directory (expand-file-name dir)))
         (ghostel-buffer-name (devops--ghostel-buffer-name default-directory))
         (open (and (get-buffer ghostel-buffer-name) t))
         (ghostel-environment (append (unless open
                                        (devops--ghostel-environment env-vars))
                                      ghostel-environment)))
    (cons (ghostel) open)))

(defun devops--open-ghostel (dir env-vars body)
  "Pop to the ghostel terminal for DIR, with ENV-VARS exported.
A new terminal starts with ENV-VARS in its environment.  A terminal
already open gets ENV-VARS and BODY pasted at its prompt, not run.
A new one does not, since its shell would run each pasted line as it
started; BODY is in the kill ring for it."
  (pcase-let ((`(,buf . ,open) (devops--ghostel-terminal dir env-vars)))
    (when-let* ((open)
                (text (devops--terminal-input env-vars body)))
      (with-current-buffer buf
        (ghostel-paste-string text)))))

(defun devops--ghostel-busy-p ()
  "Non-nil when the current ghostel terminal is not at a shell prompt."
  (or (ghostel-alt-screen-p)
      (ghostel-command-running-p)))

(defun devops--run-in-ghostel (dir env-vars body &optional run)
  "Run BODY in the ghostel terminal for DIR, with ENV-VARS exported.
A terminal already open gets ENV-VARS as `export' lines, and is refused
while a command runs in it.  A new one gets them in its environment,
and BODY as typeahead its shell reads once it starts.  RUN, when given,
is the run `devops-terminal-run-functions' are told the end of."
  (pcase-let ((`(,buf . ,open) (devops--ghostel-terminal dir env-vars)))
    (with-current-buffer buf
      (when (and open (devops--ghostel-busy-p))
        (user-error "Terminal %s is busy" (buffer-name)))
      (when run
        (devops--terminal-run-watch run buf))
      (ghostel-paste-string
       (devops--terminal-input (and open env-vars) body))
      (ghostel-send-key "return"))))

;;; Terminal runs, for a package that logs runs

(defvar devops-terminal-run-functions nil
  "Functions called when `devops-run-in-terminal' runs a block.
Each is called with EVENT and RUN, in the block's buffer.  RUN is a
plist: `:id', an object that stands for this run, the same at its start
and its end; `:pos', where the block begins; `:body'; and `:dir'.

EVENT is `start' before anything is sent to the terminal.  A function
that signals an error there stops the run.

EVENT is `end' once the command is over and the terminal is back at its
prompt.  RUN then also has `:terminal', the terminal's buffer; `:exit',
the exit status, or nil when the shell did not tell; `:output', what
the terminal showed since the start, the command itself included; and
`:error', a string, when the run could not be followed to its end.

The end of a command is the shell's to tell, with the OSC 133 marks of
ghostel's shell integration.  Without them a local terminal is over
when nothing runs in it any more, and the end of a remote one is only
known when it is closed.")

(defvar devops--terminal-runs nil
  "The terminal runs being followed, as (BUFFER . RUN), BUFFER a terminal.
RUN is the plist of `devops-terminal-run-functions', with what is known
of the run so far.")

(defvar devops--terminal-run-timer nil
  "The timer that looks at `devops--terminal-runs'.")

(defun devops--terminal-text ()
  "Return all the text of the current ghostel terminal."
  (or (and (fboundp 'ghostel--copy-all-text)
           (bound-and-true-p ghostel--term)
           (ignore-errors (ghostel--copy-all-text ghostel--term)))
      (buffer-substring-no-properties (point-min) (point-max))))

(defun devops--terminal-output (before after)
  "Return what a terminal showed between its texts BEFORE and AFTER.
The prompt AFTER ends with is left out when it is the one BEFORE ended
with."
  (let* ((before (string-trim-right before))
         (after (string-trim-right after))
         (new (if (string-prefix-p before after)
                  (substring after (length before))
                after))
         (prompt (car (last (split-string before "\n")))))
    (string-trim
     (if (and (not (string-empty-p prompt))
              (string-suffix-p (concat "\n" prompt) new))
         (substring new 0 (- (length prompt)))
       new))))

(defun devops--terminal-run-put (entry &rest props)
  "Set PROPS, a plist, in the run of ENTRY."
  (while props
    (setcdr entry (plist-put (cdr entry) (pop props) (pop props)))))

(defun devops--terminal-run-watch (run buffer)
  "Follow RUN, about to be sent to the terminal BUFFER, to its end."
  (push (cons buffer
              (append run
                      (list :terminal buffer
                            :since (float-time)
                            :before (with-current-buffer buffer
                                      (devops--terminal-text)))))
        devops--terminal-runs)
  (add-hook 'ghostel-command-start-functions #'devops--terminal-run-started)
  (add-hook 'ghostel-command-finish-functions #'devops--terminal-run-finished)
  (unless devops--terminal-run-timer
    (setq devops--terminal-run-timer
          (run-with-timer 1 1 #'devops--terminal-run-check))))

(defun devops--terminal-run-started (buffer)
  "On `ghostel-command-start-functions': a command starts in BUFFER."
  (when-let* ((entry (assq buffer devops--terminal-runs)))
    (devops--terminal-run-put entry :ran t :done nil :marks t)))

(defun devops--terminal-run-finished (buffer exit)
  "On `ghostel-command-finish-functions': a command ends in BUFFER with EXIT.
A prompt that is drawn again tells an end with no start before it."
  (when-let* ((entry (assq buffer devops--terminal-runs))
              ((plist-get (cdr entry) :ran)))
    (devops--terminal-run-put entry :done t :exit exit :marks t)))

(defun devops--terminal-run-end (entry &optional error)
  "Tell `devops-terminal-run-functions' the end of the run of ENTRY.
ERROR, a string, is why it could not be followed to its end."
  (setq devops--terminal-runs (delq entry devops--terminal-runs))
  (let* ((buffer (car entry))
         (run (cdr entry))
         (output (if (buffer-live-p buffer)
                     (devops--terminal-output
                      (plist-get run :before)
                      (with-current-buffer buffer (devops--terminal-text)))
                   ""))
         (run (list :id (plist-get run :id)
                    :pos (plist-get run :pos)
                    :body (plist-get run :body)
                    :dir (plist-get run :dir)
                    :terminal buffer
                    :exit (plist-get run :exit)
                    :output output
                    :error error))
         (origin (marker-buffer (plist-get run :pos))))
    (with-current-buffer (if (buffer-live-p origin) origin (current-buffer))
      (run-hook-with-args 'devops-terminal-run-functions 'end run))))

(defun devops--terminal-run-check ()
  "End the terminal runs that are over."
  (dolist (entry (copy-sequence devops--terminal-runs))
    (with-demoted-errors "devops: %S"
      (let* ((buffer (car entry))
             (run (cdr entry)))
        (cond
         ((not (buffer-live-p buffer))
          (devops--terminal-run-end entry "The terminal was closed"))
         ((with-current-buffer buffer (devops--ghostel-busy-p))
          (devops--terminal-run-put entry :ran t))
         ((plist-get run :done)
          (devops--terminal-run-end entry))
         ;; No marks from this shell: all there is to go by is that
         ;; nothing runs, which a remote terminal cannot tell.
         ((and (not (plist-get run :marks))
               (not (file-remote-p (plist-get run :dir)))
               (or (plist-get run :ran)
                   (> (- (float-time) (plist-get run :since)) 5)))
          (devops--terminal-run-end entry))))))
  (unless devops--terminal-runs
    (devops--terminal-run-unwatch)))

(defun devops--terminal-run-unwatch ()
  "Stop following terminal runs."
  (setq devops--terminal-runs nil)
  (remove-hook 'ghostel-command-start-functions #'devops--terminal-run-started)
  (remove-hook 'ghostel-command-finish-functions
               #'devops--terminal-run-finished)
  (when devops--terminal-run-timer
    (cancel-timer devops--terminal-run-timer)
    (setq devops--terminal-run-timer nil)))

(defun devops--open-terminal-at-dir (dir &optional env-vars body)
  "Open `devops-terminal-program' in DIR with ENV-VARS exported.
BODY, a src block's body or nil, is for the program to offer at the
prompt."
  (pcase devops-terminal-program
    ('ghostty
     (let ((ghostty (devops--ghostty-command dir env-vars)))
       (message "Calling process:\n%s" (string-join ghostty " "))
       (apply #'start-process "devops-terminal" nil ghostty)))
    ('ghostel
     (devops--open-ghostel dir env-vars body))))

(defun devops-src-block-env-vars ()
  "Return alist of evaluated :var params from current src block."
  (when (derived-mode-p 'org-mode)
    (when-let* ((info (org-babel-get-src-block-info)))
      (let ((params (nth 2 info)))
        (delq nil
              (mapcar (lambda (p)
                        (when (eq (car p) :var)
                          (let* ((spec (cdr p))
                                 (name (if (consp spec) (car spec)
                                         (car (split-string (format "%s" spec) "="))))
                                 (value (if (consp spec) (cdr spec)
                                          (org-babel-ref-resolve
                                           (cadr (split-string (format "%s" spec) "="))))))
                            (cons (format "%s" name) value))))
                      params))))))

(defun devops--src-block-body ()
  "Return the body of the current src block, or nil."
  (when (derived-mode-p 'org-mode)
    (when-let* ((info (org-babel-get-src-block-info 'light)))
      (let ((body (org-trim (nth 1 info))))
        (unless (string-empty-p body) body)))))

;;;###autoload
(defun devops-open-terminal-dwim ()
  "Open `devops-terminal-program' at the heading's target.
With no target, open it in `default-directory'.  In a shell src block,
export the block's :var arguments as environment variables and copy its
body to the kill ring.  Ghostel also pastes them at the prompt of a
terminal already open at the target."
  (interactive)
  (let* ((dir (or (devops--heading-target-dir) default-directory))
         (env-vars (devops-src-block-env-vars))
         (lang (org-element-property :language (org-element-at-point)))
         (body (and (member lang '("shell" "sh"))
                    (devops--src-block-body))))
    (when body
      (kill-new body)
      (message "Source block copied to kill ring."))
    (devops--open-terminal-at-dir dir env-vars body)))

(defun devops--block-terminal-dir (params)
  "Return the terminal directory for a src block with PARAMS.
Its own `:dir', else the heading's target unless the block opted out
with `:target nil', else `default-directory'."
  (or (cdr (assq :dir params))
      (unless (devops--target-opted-out-p nil params)
        (devops--heading-target-dir))
      default-directory))

;;;###autoload
(defun devops-run-in-terminal ()
  "Run the shell src block at point in a ghostel terminal at its target.
The terminal is the one `devops-open-terminal-dwim' opens there, so
the block runs where you can watch it and answer its prompts.  The
block's :var arguments are exported first."
  (interactive)
  (let* ((info (and (derived-mode-p 'org-mode)
                    (org-babel-get-src-block-info 'no-eval)))
         (body (and (member (nth 0 info) '("sh" "bash" "shell"))
                    (devops--src-block-body))))
    (unless body
      (user-error "Not in a shell src block with a body"))
    (let* ((dir (devops--block-terminal-dir (nth 2 info)))
           (env-vars (devops-src-block-env-vars))
           (run (and devops-terminal-run-functions
                     (list :id (make-symbol "run")
                           :pos (copy-marker (nth 5 info))
                           :body body
                           :dir dir))))
      (when run
        (run-hook-with-args 'devops-terminal-run-functions 'start run))
      (condition-case err
          (devops--run-in-ghostel dir env-vars body run)
        (error
         (when run
           (setq devops--terminal-runs
                 (cl-remove-if (lambda (entry)
                                 (eq (plist-get (cdr entry) :id)
                                     (plist-get run :id)))
                               devops--terminal-runs))
           (run-hook-with-args 'devops-terminal-run-functions 'end
                               (append run
                                       (list :error
                                             (error-message-string err)))))
         (signal (car err) (cdr err)))))))

(defun devops-unload-function ()
  "Turn `devops-mode' off, removing its advice before unloading.
Return nil, so the rest of the unloading proceeds as usual."
  (devops-mode -1)
  (devops--terminal-run-unwatch)
  (setq org-link-parameters (assoc-delete-all "target" org-link-parameters))
  (org-link-make-regexps)
  nil)

(provide 'devops)

;;; devops.el ends here
