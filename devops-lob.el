;;; devops-lob.el --- Per-project Library-of-Babel management -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kyle S Passarelli

;; Author: Kyle S Passarelli <kyle.passarelli@gmail.com>
;; Assisted-by: Claude:claude-opus-5-5
;; URL: https://github.com/kpassapk/devops.el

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
;; A project's `tools.org' holds named src blocks that every org file in
;; the project can call:
;;
;;   #+call: deploy(env="prod")
;;
;; Nothing loads on its own.  Load a project's tools.org by hand:
;;
;; - `devops-lob-load-project-tools'    load the current project's tools.org
;; - `devops-lob-unload-project-tools'  remove them again
;; - `devops-lob-reload-project-tools'  pick up edits to tools.org
;; - `devops-lob-unload-all'            remove every project's tools
;;
;; `devops-lob-tool-blocks' lists what is loaded.
;;
;; A heading can also name its own tools in a property, which Org
;; accumulates down the outline (`:TOOLS+:' adds, children inherit):
;;
;;   :PROPERTIES:
;;   :TOOLS:   [[target:forge:tools.org]]
;;   :TOOLS+:  [[target:devops_el:tools.org]]
;;   :END:
;;
;; A link may be [[target:TAG:PATH]] or [[file:PATH]], with or without
;; a description.  Files load in the order written and the last one
;; wins on a name.  A `#+call:' there looks first in the buffer's named
;; blocks, then in these tools, then in the global Library of Babel; so
;; do a `:var' reference and a noweb reference, so a tool can use
;; another tool.  The tools are those of the heading the call or block
;; is under, and the tools files are only looked at for a name the
;; buffer does not have.  Each heading gets its own table; the global
;; library is never touched.
;;
;; A tools file is read from disk, as saved, and read again only when
;; its modification time or size changes (`devops-lob-clear-cache'
;; forgets them all).  A file that cannot be read, or a :TOOLS: value
;; that names none, is an error when a name is looked up there.  This
;; works while `devops-lob-mode' is on.
;;
;; The mode also puts `devops-lob-capf-entries' on
;; `ob-call-capf-entries-functions', so that completion after `#+call:'
;; can offer the heading's tools.  ob-call-capf is not required.
;;
;; This file doesn't need `devops-mode', and loads devops.el only to
;; resolve a target: link.  With the mode on, a `#+call:' under a tagged
;; heading runs on that heading's target like any other block.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'ob-lob)
(require 'ob-ref)
(require 'project)

(declare-function devops--target-link-resolve "devops" (link))

(defvar devops--lob-project-registry nil
  "Alist of (ROOT-STRING . (SYMBOL...)) for loaded project LOB tools.")

(defun devops--lob-names-in-file (file)
  "Return symbols of named src blocks in FILE without modifying LOB."
  (let (names)
    (org-babel-map-src-blocks file
      (when-let* ((name (nth 4 (org-babel-get-src-block-info 'no-eval))))
        (push (intern name) names)))
    (nreverse names)))

(defun devops--lob-do-load (root tools-file)
  "Ingest TOOLS-FILE and register entry names under ROOT."
  (let ((names (devops--lob-names-in-file tools-file)))
    (org-babel-lob-ingest tools-file)
    (push (cons root names) devops--lob-project-registry)
    (message "devops: loaded %d LOB entries from %s" (length names) tools-file)))

;;;###autoload
(defun devops-lob-load-project-tools ()
  "Load tools.org from current project root into the org-babel LOB."
  (interactive)
  (if-let* ((proj (project-current nil))
            (root (project-root proj))
            (file (expand-file-name "tools.org" root)))
      (cond
       ((assoc root devops--lob-project-registry)
        (message "devops: already loaded for %s" root))
       ((not (file-readable-p file))
        (message "devops: no tools.org in %s" root))
       (t (devops--lob-do-load root file)))
    (message "devops: no project at current buffer")))

;;;###autoload
(defun devops-lob-unload-project-tools ()
  "Remove org-babel LOB entries loaded from current project's tools.org."
  (interactive)
  (if-let* ((proj (project-current nil))
            (root (project-root proj))
            (entry (assoc root devops--lob-project-registry)))
      (let ((names (cdr entry)))
        (dolist (sym names)
          (setq org-babel-library-of-babel
                (assq-delete-all sym org-babel-library-of-babel)))
        (setq devops--lob-project-registry
              (assoc-delete-all root devops--lob-project-registry))
        (message "devops: unloaded %d LOB entries for %s" (length names) root))
    (message "devops: nothing to unload for current project")))

;;;###autoload
(defun devops-lob-reload-project-tools ()
  "Unload then reload tools.org for current project."
  (interactive)
  (devops-lob-unload-project-tools)
  (devops-lob-load-project-tools))

;;;###autoload
(defun devops-lob-unload-all ()
  "Unload all project LOB entries tracked by devops."
  (interactive)
  (dolist (entry devops--lob-project-registry)
    (dolist (sym (cdr entry))
      (setq org-babel-library-of-babel
            (assq-delete-all sym org-babel-library-of-babel))))
  (setq devops--lob-project-registry nil)
  (message "devops: all project LOB entries unloaded"))

(defconst devops--lob-advice
  '((org-babel-lob--src-info . devops--lob-src-info-advice)
    (org-babel-ref-resolve . devops--lob-ref-resolve-advice)
    (org-babel-expand-noweb-references . devops--lob-noweb-advice))
  "The (FUNCTION . ADVICE) pairs `devops-lob-mode' puts in place.")

;;;###autoload
(define-minor-mode devops-lob-mode
  "Look up `#+call:' tools named by :TOOLS: and :TOOLS+: properties.
See the Commentary.  Nothing is loaded from the project unasked."
  :global t
  :group 'devops
  (dolist (pair devops--lob-advice)
    (if devops-lob-mode
        (advice-add (car pair) :around (cdr pair))
      (advice-remove (car pair) (cdr pair))))
  (if devops-lob-mode
      (add-hook 'ob-call-capf-entries-functions #'devops-lob-capf-entries)
    (remove-hook 'ob-call-capf-entries-functions #'devops-lob-capf-entries)))

;;;###autoload
(defun devops-lob-tool-blocks (&optional regexp)
  "Return (NAME LANG VARS) for each Library of Babel entry.
VARS are the entry's `:var' header arguments.  With REGEXP, return only
the entries whose name matches it."
  (mapcar (lambda (entry)
            (let* ((name (car entry))
                   (info (cdr entry))
                   (lang (nth 0 info))
                   (params (nth 2 info))
                   (filtered (seq-filter (lambda (p)
                                           (memq (car p) '(:var)))
                                         params)))
              (list name lang filtered)))
          (seq-filter (lambda (entry)
                        (or (null regexp)
                            (string-match-p regexp (symbol-name (car entry)))))
                      org-babel-library-of-babel)))

;;; Per-heading tools (:TOOLS: / :TOOLS+:)

(defvar devops--lob-file-cache (make-hash-table :test #'equal)
  "Map a tools file name to (STAMP . ENTRIES), ENTRIES a LOB alist.
STAMP is the file's modification time and size when it was read.")

(defvar devops--lob-own-headers (make-hash-table :test #'eq :weakness 'key)
  "Map the info of a tool to the header arguments its file writes for it.
The info itself is merged with Org's defaults, so it does not say
whether the tool chose, say, `:session none'.")

(defun devops--lob-record-own-headers (entries)
  "Record the header arguments the current buffer writes for ENTRIES."
  (org-babel-map-src-blocks nil
    (let* ((sym (intern-soft (concat "org-babel-default-header-args:" lang)))
           (info (cl-progv (cons 'org-babel-default-header-args
                                 (and sym (boundp sym) (list sym)))
                     nil
                   (org-babel-get-src-block-info 'no-eval)))
           (entry (and (nth 4 info) (assoc-string (nth 4 info) entries))))
      (when entry
        (puthash (cdr entry) (nth 2 info) devops--lob-own-headers)))))

(defun devops--lob-own-header-args (name)
  "Return the header arguments written on the tool NAME, or nil.
NAME is looked up in the tools of the heading at point; Org's defaults
are left out."
  (when-let* ((entry (assoc-string name (devops--lob-heading-table))))
    (gethash (cdr entry) devops--lob-own-headers)))

(defun devops--lob-read-file (file)
  "Return the LOB entries of the named src blocks in FILE, as saved.
FILE is read from disk into a temporary buffer: a buffer visiting it is
neither used nor asked about, and `org-babel-library-of-babel' is not
changed."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((default-directory (or (file-name-directory file) default-directory))
          (org-babel-library-of-babel nil)
          (inhibit-message t))
      (delay-mode-hooks (org-mode))
      (org-babel-lob-ingest)
      (devops--lob-record-own-headers org-babel-library-of-babel)
      org-babel-library-of-babel)))

(defun devops--lob-file-entries (file)
  "Return the LOB entries of named src blocks in FILE, cached.
FILE is read again when its modification time or size changes.  Entries
are not added to `org-babel-library-of-babel'."
  (let* ((attrs (or (file-attributes file)
                    (user-error "Tools file not readable: %s" file)))
         (stamp (cons (file-attribute-modification-time attrs)
                      (file-attribute-size attrs)))
         (hit (gethash file devops--lob-file-cache)))
    (if (and hit (equal (car hit) stamp))
        (cdr hit)
      (let ((entries (devops--lob-read-file file)))
        (puthash file (cons stamp entries) devops--lob-file-cache)
        entries))))

(defun devops--lob-link-file (link)
  "Return the file that LINK, the target of a :TOOLS: link, names.
LINK is target:TAG:PATH, file:PATH or a bare PATH; a ::SEARCH suffix is
dropped."
  (let ((path (replace-regexp-in-string "::.*\\'" "" link)))
    (cond
     ((string-prefix-p "target:" path)
      (require 'devops)
      (devops--target-link-resolve (substring path 7)))
     ((string-prefix-p "file:" path)
      (expand-file-name (substring path 5)))
     ((string-match-p "\\`\\(?:[~.]?/\\|[^:]+\\'\\)" path)
      (expand-file-name path))
     (t (user-error "Not a file or target link in :TOOLS:: %s" link)))))

(defun devops--lob-tool-files ()
  "Return the tools files named by :TOOLS: and :TOOLS+: at point, in order.
Signal a `user-error' for a value that names no file."
  (let ((value (org-entry-get nil "TOOLS" t))
        links)
    (when (and value (not (string-blank-p value)))
      (let ((start 0))
        (while (string-match org-link-bracket-re value start)
          (push (org-link-unescape (match-string 1 value)) links)
          (setq start (match-end 0))))
      (unless links
        (user-error "No [[target:...]] or [[file:...]] link in :TOOLS:: %s"
                    value)))
    (mapcar #'devops--lob-link-file (nreverse links))))

(defun devops--lob-heading-table ()
  "Return the LOB alist for the tools of the block or call being run.
That is the one at `org-babel-current-src-block-location', or else at
point.  Later files override earlier ones.  Return nil when there are no
tools; signal a `user-error' when a tools file cannot be read."
  (when (derived-mode-p 'org-mode)
    (let ((loc org-babel-current-src-block-location)
          table)
      (org-with-point-at (and (or (integerp loc) (and (markerp loc)
                                                      (marker-buffer loc)))
                              loc)
        (dolist (file (devops--lob-tool-files))
          (dolist (entry (devops--lob-file-entries file))
            (setq table (cons entry (assq-delete-all (car entry) table))))))
      (nreverse table))))

(defun devops--lob-src-info-advice (orig ref &rest args)
  "Call ORIG on REF and ARGS; put the heading's tools before the global LOB.
The tools files are only looked at when REF is not in the buffer."
  (let ((info (apply orig ref args)))
    (if (and info
             (not (eq info (cdr (assoc-string
                                 ref org-babel-library-of-babel)))))
        info                            ; found in the buffer
      (or (cdr (assoc-string ref (devops--lob-heading-table)))
          info))))

(defun devops--lob-ref-in-buffer-p (ref)
  "Non-nil when REF, as given to `org-babel-ref-resolve', is named in the buffer."
  (let ((name ref)
        (case-fold-search t))
    ;; Drop an index and arguments, as `org-babel-ref-resolve' does.
    (when (string-match "\\[\\([^\\[]*\\)\\]$" name)
      (setq name (substring name 0 (match-beginning 0))))
    (when (string-match "^\\(.+?\\)\\(\\[\\(.*\\)\\]\\|\\(\\)\\)(\\(.*\\))$" name)
      (setq name (match-string 1 name)))
    (with-current-buffer (or org-babel-exp-reference-buffer (current-buffer))
      (org-with-wide-buffer
       (goto-char (point-min))
       (catch :found
         (while (re-search-forward
                 (org-babel-named-data-regexp-for-name name) nil t)
           (when (and (not (org-in-commented-heading-p))
                      (equal (org-element-property :name (org-element-at-point))
                             name))
             (throw :found t))))))))

(defmacro devops--lob-with-tools (needed &rest body)
  "Run BODY with the heading's tools ahead of the global LOB, if NEEDED.
The tools are bound for the whole of BODY, so that a tool can refer to
another one; a change BODY makes to `org-babel-library-of-babel' is lost."
  (declare (indent 1))
  (let ((table (make-symbol "table")))
    `(let ((,table (and ,needed (devops--lob-heading-table))))
       (if ,table
           (let ((org-babel-library-of-babel
                  (append ,table org-babel-library-of-babel)))
             ,@body)
         ,@body))))

(defun devops--lob-ref-resolve-advice (orig ref)
  "Call ORIG on REF with the heading's tools ahead of the global LOB.
This is how a `:var' of a tool, or of a block under the heading, finds
another tool."
  (devops--lob-with-tools (not (devops--lob-ref-in-buffer-p ref))
    (funcall orig ref)))

(defun devops--lob-noweb-advice (orig &optional info &rest args)
  "Call ORIG on INFO and ARGS with the heading's tools ahead of the global LOB.
This is how a noweb reference finds a tool."
  (devops--lob-with-tools (or (null info)
                              (string-match-p (org-babel-noweb-wrap)
                                              (or (nth 1 info) "")))
    (apply orig info args)))

(defun devops-lob-capf-entries ()
  "Return the LOB entries of the tools of the heading at point.
They have the form of `org-babel-library-of-babel', for completion to
offer; see `ob-call-capf-entries-functions'.  Return nil when there are
no tools.  A tools file that cannot be read is reported with a message,
not signalled, so that it does not break completion."
  (condition-case err
      (devops--lob-heading-table)
    (error
     (message "devops: no tools to complete: %s" (error-message-string err))
     nil)))

(defun devops-lob-clear-cache ()
  "Forget every cached tools file."
  (interactive)
  (clrhash devops--lob-file-cache))

(provide 'devops-lob)

;;; devops-lob.el ends here
