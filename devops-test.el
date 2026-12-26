;; devops-test.el --- Tests for devops.el  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'ob-shell)
(require 'tramp)
(require 'devops)
(require 'devops-lob)
(require 'devops-drift)

;; Owned by ob-call-capf, which the suite does not load.
(defvar ob-call-capf-entries-functions)

(devops-mode 1)

;;; Helpers

(defmacro devops-test--with-org (text &rest body)
  "Run BODY in a temp `org-mode' buffer containing TEXT, point at end."
  (declare (indent 1))
  `(with-temp-buffer
     (org-mode)
     (insert ,text)
     (goto-char (point-max))
     ,@body))

(defmacro devops-test--with-local-target (dir-var &rest body)
  "Create a fresh local target directory bound to DIR-VAR for BODY.
DIR-VAR is bound to an absolute path ending in \"/\".  Used as a #+TARGET
value so tangling writes to the local filesystem (no remote/TRAMP).
The directory is removed afterwards."
  (declare (indent 1))
  `(let ((,dir-var (file-name-as-directory
                    (make-temp-file "devops-target-" t))))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,dir-var t))))

;;; Mode and advice

(ert-deftest devops-mode-advice-test ()
  "The mode adds the execution advice on, and removes it off."
  (unwind-protect
      (progn
        (devops-mode -1)
        (should-not (advice-member-p #'devops--execute-on-target
                                     'org-babel-execute-src-block))
        (should-not (advice-member-p #'devops--resolve-ref-sync
                                     'org-babel-ref-resolve))
        (devops-mode 1)
        (should (advice-member-p #'devops--execute-on-target
                                 'org-babel-execute-src-block))
        (should (advice-member-p #'devops--detach-stdin
                                 'org-babel-sh-evaluate))
        (should (advice-member-p #'devops--resolve-ref-sync
                                 'org-babel-ref-resolve)))
    (devops-mode 1)))

(ert-deftest devops-mode-off-no-target-test ()
  "With the mode off, a block under a target's tag runs where org says."
  (unwind-protect
      (devops-test--with-local-target target
        (devops-mode -1)
        (devops-test--with-org
            (format (concat "#+TARGET: %s (local)\n\n"
                            "* Run\t\t:local:\n\n"
                            "#+begin_src sh\npwd\n#+end_src\n")
                    target)
          (goto-char (point-min))
          (re-search-forward "begin_src")
          (let* ((org-confirm-babel-evaluate nil)
                 (result (org-babel-execute-src-block)))
            (should (equal (file-name-as-directory (file-truename (org-trim result)))
                           (file-name-as-directory
                            (file-truename default-directory)))))))
    (devops-mode 1)))

(ert-deftest devops--tangle-subtree-advice-scoped-test ()
  "The tangle plan advice is in place only while devops tangles."
  (let (during)
    (devops-test--with-org
        "* H\n#+begin_src sh :tangle a.sh\necho\n#+end_src\n"
      (devops--tangle-subtree
       (current-buffer) (point-min)
       (lambda (_path _params _file)
         (setq during (advice-member-p #'devops--redirect-tangle-plan
                                       'org-babel-tangle-collect-blocks))
         nil)))
    (should during)
    (should-not (advice-member-p #'devops--redirect-tangle-plan
                                 'org-babel-tangle-collect-blocks))))

(ert-deftest devops-unload-function-test ()
  "Unloading turns the mode off and lets the standard unload proceed."
  (unwind-protect
      (progn
        (should-not (devops-unload-function))
        (should-not devops-mode)
        (should-not (advice-member-p #'devops--execute-on-target
                                     'org-babel-execute-src-block))
        (should-not (assoc "target" org-link-parameters)))
    (devops-mode 1)
    (org-link-set-parameters "target"
                             :follow #'devops--target-link-follow
                             :complete #'devops--target-link-complete)))

;;; Keyword parsing

(ert-deftest devops--parse-target-keyword-test ()
  "Parse #+TARGET value into (TAG . TARGET)."
  (should (equal (devops--parse-target-keyword "/ssh:host1: (server1)")
                 '("server1" . "/ssh:host1:")))
  (should (equal (devops--parse-target-keyword "/srv/app/ (local)")
                 '("local" . "/srv/app/")))
  (should (null (devops--parse-target-keyword "malformed")))
  (should (null (devops--parse-target-keyword "/no/tag/here"))))

(ert-deftest devops--parse-target-keyword-link-style-test ()
  "A #+TARGET value may name its tag first, like #+LINK."
  (should (equal (devops--parse-target-keyword "server1 /ssh:host1:")
                 '("server1" . "/ssh:host1:")))
  (should (equal (devops--parse-target-keyword "local /srv/app/")
                 '("local" . "/srv/app/")))
  ;; A relative directory in the old form is not read as a tag.
  (should (equal (devops--parse-target-keyword "app (local)")
                 '("local" . "app")))
  (should (null (devops--parse-target-keyword "server"))))

(ert-deftest devops-target-tag-alist-mixed-test ()
  "Both #+TARGET forms may appear in one buffer."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n"
              "#+TARGET: t2 /srv/two/\n\n"
              "* Heading\n")
    (should (equal (devops-target-tag-alist)
                   '(("t1" . "/srv/one/") ("t2" . "/srv/two/"))))))

(ert-deftest devops-target-tag-alist-test ()
  "Build tag->target alist from #+TARGET keywords."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n"
              "#+TARGET: /srv/two/ (t2)\n"
              "#+TITLE: Test\n\n"
              "* Heading\n")
    (should (equal (devops-target-tag-alist)
                   '(("t1" . "/srv/one/")
                     ("t2" . "/srv/two/"))))))

(ert-deftest devops--resolve-target-for-tag-test ()
  "Resolve a tag to its target."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n"
              "#+TARGET: /srv/two/ (t2)\n\n"
              "* Heading\n")
    (should (equal (devops--resolve-target-for-tag "t1") "/srv/one/"))
    (should (equal (devops--resolve-target-for-tag "t2") "/srv/two/"))
    (should (null (devops--resolve-target-for-tag "unknown")))))

;;; Heading tag resolution

(ert-deftest devops-heading-targets-test ()
  "Find matching target tags on the current heading."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n\n"
              "* Deploy\t\t:t1:\n")
    (org-back-to-heading)
    (should (equal (devops-heading-targets)
                   '(("t1" . "/srv/one/"))))))

(ert-deftest devops-heading-targets-no-match-test ()
  "Return nil when heading tags match no #+TARGET."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n\n"
              "* Heading\t\t:other:\n")
    (org-back-to-heading)
    (should (null (devops-heading-targets)))))

(ert-deftest devops--heading-target-dir-single-test ()
  "Return the target dir for a single matching tag."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n\n"
              "* Deploy\t\t:t1:\n")
    (org-back-to-heading)
    (should (equal (devops--heading-target-dir) "/srv/one/"))))

(ert-deftest devops--heading-target-dir-no-match-test ()
  "Return nil when no tag matches."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n\n"
              "* Heading\t\t:other:\n")
    (org-back-to-heading)
    (should (null (devops--heading-target-dir)))))

(ert-deftest devops-set-header-args-from-tags-test ()
  "Set :header-args :dir from heading tag and #+TARGET."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n\n"
              "* Download\t\t:t1:\n")
    (org-back-to-heading)
    (devops-set-header-args-from-tags)
    (should (equal (org-entry-get nil "header-args") ":dir /srv/one/"))))

;;; target: links

(ert-deftest devops--target-link-destination-test ()
  "A link joins files as tangling does, and URLs with one slash."
  (should (equal (devops--target-link-destination "/ssh:host:" "etc/x.conf")
                 "/ssh:host:etc/x.conf"))
  (should (equal (devops--target-link-destination "/ssh:host:/srv" "/etc/x")
                 "/ssh:host:/etc/x"))
  (should (equal (devops--target-link-destination "/ssh:host:/srv" "")
                 "/ssh:host:/srv"))
  (should (equal (devops--target-link-destination "https://grafana.example.com/"
                                                  "/d/abc")
                 "https://grafana.example.com/d/abc"))
  (should (equal (devops--target-link-destination "https://example.com" "a/b")
                 "https://example.com/a/b")))

(ert-deftest devops--target-link-resolve-test ()
  "A link resolves its tag through the buffer's #+TARGET keywords."
  (devops-test--with-org
      (concat "#+TARGET: web /ssh:web1:/srv/\n"
              "#+TARGET: dash https://dash.example.com\n")
    (should (equal (devops--target-link-resolve "web:app/x.conf")
                   "/ssh:web1:/srv/app/x.conf"))
    (should (equal (devops--target-link-resolve "web") "/ssh:web1:/srv/"))
    (should (equal (devops--target-link-resolve "dash:status")
                   "https://dash.example.com/status"))
    (should-error (devops--target-link-resolve "nope:x") :type 'user-error)))

(ert-deftest devops-target-link-follow-test ()
  "Following a link visits the file, or browses a URL."
  (devops-test--with-local-target target
    (with-temp-file (expand-file-name "x.txt" target) (insert "hi\n"))
    (devops-test--with-org
        (format "#+TARGET: local %s\n#+TARGET: dash https://d.example\n"
                target)
      (let ((org-buf (current-buffer))
            browsed)
        (devops--target-link-follow "local:x.txt" nil)
        (unwind-protect
            (should (equal buffer-file-name
                           (expand-file-name "x.txt" target)))
          (kill-buffer))
        (with-current-buffer org-buf
          (cl-letf (((symbol-function 'browse-url)
                     (lambda (url &rest _) (setq browsed url))))
            (devops--target-link-follow "dash:a" nil)))
        (should (equal browsed "https://d.example/a"))))))

;;; Target/path joining

(ert-deftest devops--join-target-test ()
  "Join a target prefix and a relative path with exactly one separator."
  ;; Directory targets with and without a trailing slash.
  (should (equal (devops--join-target "/srv/app/" "foo.txt") "/srv/app/foo.txt"))
  (should (equal (devops--join-target "/srv/app" "foo.txt") "/srv/app/foo.txt"))
  ;; Relative targets must not glue onto the filename ("." -> "./", not ".foo").
  (should (equal (devops--join-target "." "foo.txt") "./foo.txt"))
  (should (equal (devops--join-target ".." "foo.txt") "../foo.txt"))
  (should (equal (devops--join-target "./" "foo.txt") "./foo.txt"))
  (should (equal (devops--join-target "../" "foo.txt") "../foo.txt"))
  ;; TRAMP host prefix: a trailing ":" means the remote login dir, no slash.
  (should (equal (devops--join-target "/ssh:host:" "foo.txt") "/ssh:host:foo.txt"))
  ;; TRAMP path with an explicit directory still gets a single separator.
  (should (equal (devops--join-target "/ssh:host:/etc" "foo.txt")
                 "/ssh:host:/etc/foo.txt"))
  (should (equal (devops--join-target "/ssh:host:/etc/" "foo.txt")
                 "/ssh:host:/etc/foo.txt"))
  ;; A relative subdirectory keeps its shape, spelled either way.
  (should (equal (devops--join-target "/ssh:host:" "dir/foo.txt")
                 "/ssh:host:dir/foo.txt"))
  (should (equal (devops--join-target "/ssh:host:" "./dir/foo.txt")
                 "/ssh:host:dir/foo.txt"))
  (should (equal (devops--join-target "/srv/app" "./dir/foo.txt")
                 "/srv/app/dir/foo.txt"))
  ;; "." as a target and "./" on the path collapse to one "./".
  (should (equal (devops--join-target "." "./foo.txt") "./foo.txt")))

(ert-deftest devops--split-target-test ()
  "Split a target into its TRAMP prefix and its directory part."
  (should (equal (devops--split-target "/srv/app") '("" . "/srv/app")))
  (should (equal (devops--split-target ".") '("" . ".")))
  (should (equal (devops--split-target "/ssh:host:") '("/ssh:host:" . "")))
  (should (equal (devops--split-target "/ssh:host:/etc") '("/ssh:host:" . "/etc")))
  ;; Multi-hop: the whole hop chain is the prefix (`file-remote-p' would
  ;; report only "/podman:box:").
  (should (equal (devops--split-target "/ssh:host|podman:box:")
                 '("/ssh:host|podman:box:" . ""))))

(ert-deftest devops--join-target-absolute-path-test ()
  "An absolute :tangle path is absolute on the target's machine."
  ;; The TRAMP prefix survives; the target's directory does not.
  (should (equal (devops--join-target "/ssh:host:" "/etc/app.conf")
                 "/ssh:host:/etc/app.conf"))
  (should (equal (devops--join-target "/ssh:host:/opt/app" "/etc/app.conf")
                 "/ssh:host:/etc/app.conf"))
  (should (equal (devops--join-target "/ssh:host|podman:box:/opt" "/etc/app.conf")
                 "/ssh:host|podman:box:/etc/app.conf"))
  ;; A local directory target has no prefix to keep, so the path stands alone.
  (should (equal (devops--join-target "/srv/app/" "/etc/app.conf")
                 "/etc/app.conf"))
  (should (equal (devops--join-target "." "/etc/app.conf") "/etc/app.conf")))

(ert-deftest devops--join-target-home-path-test ()
  "A \"~\" :tangle path is the home directory on the target's machine."
  (should (equal (devops--join-target "/ssh:host:" "~/foo.txt")
                 "/ssh:host:~/foo.txt"))
  ;; Not "/ssh:host:/opt/app/~/foo.txt", which names a directory called "~".
  (should (equal (devops--join-target "/ssh:host:/opt/app" "~/foo.txt")
                 "/ssh:host:~/foo.txt"))
  (should (equal (devops--join-target "/ssh:host:/opt/app" "~admin/foo.txt")
                 "/ssh:host:~admin/foo.txt"))
  (should (equal (devops--join-target "/srv/app/" "~/foo.txt") "~/foo.txt")))

;;; Tangle destinations

(defun devops-test--file-contents (file)
  "Return the contents of FILE as a string."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(ert-deftest devops--tangle-destination-test ()
  "A :tangle path is retargeted onto the target, as it reads there."
  (let ((dest (lambda (target path)
                (devops--tangle-destination target path nil "/org/ignored"))))
    (should (equal (funcall dest "/ssh:host1:" "~/foo.txt")
                   "/ssh:host1:~/foo.txt"))
    (should (equal (funcall dest "/srv/app" "foo.txt") "/srv/app/foo.txt"))
    (should (equal (funcall dest "/ssh:host1:" "./dir/bar.txt")
                   "/ssh:host1:dir/bar.txt"))
    (should (equal (funcall dest "/ssh:host1:/opt/app" "/etc/app.conf")
                   "/ssh:host1:/etc/app.conf"))))

(ert-deftest devops--tangle-destination-keeps-org-file-test ()
  "Org's own destination stands where there is no path to retarget."
  ;; `:tangle yes' names a file after the org file, not a path.
  (should (equal (devops--tangle-destination "/ssh:host1:" "yes" nil "/org/x.sh")
                 "/org/x.sh"))
  ;; Already names its machine: not double-prefixed.
  (should (equal (devops--tangle-destination
                  "/ssh:host1:" "/ssh:other:~/a" nil "/ssh:other:~/a")
                 "/ssh:other:~/a"))
  ;; Opted out with `:target nil': lands where org puts it, locally.
  (should (equal (devops--tangle-destination
                  "/ssh:host1:" "bar.txt" '((:target . "nil")) "/org/bar.txt")
                 "/org/bar.txt")))

(ert-deftest devops--redirect-tangle-plan-test ()
  "Blocks regroup by redirected file, in order; a nil destination drops one."
  (let* ((block (lambda (path body)
                  (cons "sh" (list 1 "x.org" nil "h:1"
                                   (list (cons :tangle path)) body nil))))
         (plan (list (list "/o/a" (funcall block "a" "1"))
                     (list "/o/b" (funcall block "b" "2") (funcall block "b" "3"))
                     (list "/o/c" (funcall block "c" "4"))))
         (devops--tangle-redirect
          (lambda (path _params _file)
            (pcase path ("a" "/t/ab") ("b" "/t/ab") ("c" nil)))))
    (let ((out (devops--redirect-tangle-plan plan)))
      (should (equal (mapcar #'car out) '("/t/ab")))
      (should (equal (mapcar (lambda (b) (nth 6 b)) (cdr (car out)))
                     '("1" "2" "3"))))))

(ert-deftest devops--redirect-tangle-plan-unbound-test ()
  "Without a redirect the plan is org's own, untouched."
  (let ((plan '(("/o/a" ("sh" 1 "x.org" nil "h:1" ((:tangle . "a")) "1" nil)))))
    (should (eq (devops--redirect-tangle-plan plan) plan))))

(ert-deftest devops--relink-test ()
  "A relative file: link is re-expressed from the block's new directory."
  (should (equal (devops--relink "file:../x.org::*Deploy" "/a/b/" "/a/")
                 "file:x.org::*Deploy"))
  (should (equal (devops--relink "file:x.org" "/a/" "/a/b/") "file:../x.org"))
  ;; Absolute and non-file links already work from anywhere.
  (should (equal (devops--relink "file:/abs/x.org::*D" "/a/" "/b/")
                 "file:/abs/x.org::*D"))
  (should (equal (devops--relink "id:123" "/a/" "/b/") "id:123"))
  (should-not (devops--relink nil "/a/" "/b/"))
  ;; On another machine only an absolute name leads back.
  (should (equal (devops--relink "file:x.org" "/a/" "/ssh:host:/srv/")
                 "file:/a/x.org")))

(ert-deftest devops-tangle-leaves-org-buffer-alone-test ()
  "Tangling neither edits nor saves the org buffer it tangles."
  (devops-test--with-local-target target
    (devops-test--with-local-target here
      (let ((org (expand-file-name "notes.org" here))
            (text (format (concat "#+TARGET: %s (local)\n\n"
                                  "* Deploy\t\t:local:\n\n"
                                  "#+begin_src txt :tangle out.txt\nhi\n#+end_src\n")
                          target))
            buf)
        (with-temp-file org (insert text))
        (unwind-protect
            (progn
              (setq buf (find-file-noselect org))
              (with-current-buffer buf
                (goto-char (point-max))
                (insert "# unsaved edit\n"))
              (devops-tangle-all buf)
              (should (file-exists-p (concat target "out.txt")))
              (with-current-buffer buf
                (should (buffer-modified-p))
                (should (equal (buffer-string) (concat text "# unsaved edit\n"))))
              ;; `org-babel-pre-tangle-hook' would have saved it.
              (should (equal (devops-test--file-contents org) text)))
          (when buf
            (with-current-buffer buf (set-buffer-modified-p nil))
            (kill-buffer buf)))))))

(ert-deftest devops-tangle-unsaved-buffer-leaves-no-files-test ()
  "A buffer visiting no file tangles without writing beside itself."
  (devops-test--with-local-target target
    (devops-test--with-local-target here
      (devops-test--with-org
          (format (concat "#+TARGET: %s (local)\n\n"
                          "* Deploy\t\t:local:\n\n"
                          "#+begin_src txt :tangle out.txt\nhi\n#+end_src\n")
                  target)
        (let ((default-directory here))
          (devops-tangle-headline (current-buffer) "Deploy"))
        (should-not (buffer-file-name))
        (should (file-exists-p (concat target "out.txt")))
        (should-not (directory-files here nil "\\`[^.]"))))))

(ert-deftest devops-tangle-inherited-tangle-test ()
  "A :tangle inherited from a `header-args' property is retargeted too."
  (devops-test--with-local-target target
    (devops-test--with-local-target here
      (devops-test--with-org
          (format (concat "#+TARGET: %s (local)\n\n"
                          "* Deploy\t\t:local:\n"
                          ":PROPERTIES:\n"
                          ":header-args: :tangle inherited.txt\n"
                          ":END:\n\n"
                          "#+begin_src txt\nhi\n#+end_src\n")
                  target)
        (let ((default-directory here))
          (devops-tangle-headline (current-buffer) "Deploy"))
        (should (file-exists-p (concat target "inherited.txt")))
        (should-not (file-exists-p (expand-file-name "inherited.txt" here)))))))

(ert-deftest devops-tangle-comments-link-test ()
  "A `:comments link' leads from the tangled file back to the org file."
  (devops-test--with-local-target target
    (devops-test--with-local-target here
      (let ((org (expand-file-name "notes.org" here))
            buf)
        (with-temp-file org
          (insert (format (concat "#+TARGET: %s (local)\n\n"
                                  "* Deploy\t\t:local:\n\n"
                                  "#+begin_src sh :tangle out.sh :comments link\n"
                                  "echo hi\n#+end_src\n")
                          target)))
        (unwind-protect
            (let ((org-babel-tangle-use-relative-file-links t))
              (setq buf (find-file-noselect org))
              (devops-tangle-all buf)
              (let ((out (devops-test--file-contents (concat target "out.sh"))))
                (should (string-match "\\[\\[file:\\([^]:]+\\)::\\*Deploy" out))
                (should (equal (expand-file-name (match-string 1 out) target)
                               org))))
          (when buf (kill-buffer buf)))))))

;;; Tangle spec

(ert-deftest devops--tangle-spec-current-heading-test ()
  "Build a one-entry spec for the current heading."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n\n"
              "* Deploy\t\t:t1:\n")
    (org-back-to-heading)
    (let ((spec (devops--tangle-spec)))
      (should (= 1 (length spec)))
      (should (equal (plist-get (car spec) :tag) "t1"))
      (should (equal (plist-get (car spec) :target) "/srv/one/")))))

(ert-deftest devops--tangle-spec-all-test ()
  "With prefix arg, build a spec covering every tagged heading."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n"
              "#+TARGET: /srv/two/ (t2)\n\n"
              "* First\t\t:t1:\n\n"
              "* Second\t\t:t2:\n")
    (let ((spec (devops--tangle-spec t)))
      (should (= 2 (length spec)))
      (should (equal (mapcar (lambda (e) (plist-get e :tag)) spec)
                     '("t1" "t2"))))))

;;; Reporting

(ert-deftest devops--tangle-report-test ()
  "Format tangle results into a status string."
  (should (equal (devops--tangle-report '(("t1" "/srv/one/" 2)))
                 "Tangled 2 file(s) to t1 (/srv/one/)"))
  (should (equal (devops--tangle-report '(("t1" "/srv/one/" 2)
                                          ("t2" "/srv/two/" 1)))
                 (concat "Tangled 2 file(s) to t1 (/srv/one/); "
                         "Tangled 1 file(s) to t2 (/srv/two/)")))
  (should (equal (devops--tangle-report nil) "No files tangled")))

;;; End-to-end tangling (local target, no remote)

(ert-deftest devops-tangle-headline-test ()
  "Tangle a named heading to a local target and check the file."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src json :tangle config.json\n"
                        "{\"name\": \"test\"}\n#+end_src\n")
                target)
      (let ((results (devops-tangle-headline (current-buffer) "Deploy")))
        (should (equal results (list (list "local" target 1))))
        (let ((out (concat target "config.json")))
          (should (file-exists-p out))
          (with-temp-buffer
            (insert-file-contents out)
            (should (search-forward "{\"name\": \"test\"}" nil t))))))))

(ert-deftest devops-tangle-custom-id-test ()
  "Tangle a heading selected by its CUSTOM_ID to a local target."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n"
                        ":PROPERTIES:\n:CUSTOM_ID: deploy-id\n:END:\n\n"
                        "#+begin_src json :tangle config.json\n"
                        "{\"name\": \"test\"}\n#+end_src\n")
                target)
      (let ((results (devops-tangle-custom-id (current-buffer) "deploy-id")))
        (should (equal results (list (list "local" target 1))))
        (should (file-exists-p (concat target "config.json")))))))

(ert-deftest devops-tangle-custom-id-trims-selector-test ()
  "A CUSTOM_ID selector with surrounding whitespace still matches.
Selectors passed straight from a `:results output' block carry a trailing
newline; the selector must be trimmed before matching."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n"
                        ":PROPERTIES:\n:CUSTOM_ID: deploy-id\n:END:\n\n"
                        "#+begin_src json :tangle config.json\n"
                        "{\"name\": \"test\"}\n#+end_src\n")
                target)
      (let ((results (devops-tangle-custom-id (current-buffer) "deploy-id\n")))
        (should (equal results (list (list "local" target 1))))
        (should (file-exists-p (concat target "config.json")))))))

(ert-deftest devops-tangle-headline-trims-selector-test ()
  "A headline selector with surrounding whitespace still matches."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src json :tangle config.json\n"
                        "{\"name\": \"test\"}\n#+end_src\n")
                target)
      (let ((results (devops-tangle-headline (current-buffer) "  Deploy\n")))
        (should (equal results (list (list "local" target 1))))
        (should (file-exists-p (concat target "config.json")))))))

(ert-deftest devops-tangle-all-test ()
  "Tangle every tagged heading to local targets."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* One\t\t:local:\n\n"
                        "#+begin_src txt :tangle a.txt\nAAA\n#+end_src\n\n"
                        "* Two\t\t:local:\n\n"
                        "#+begin_src txt :tangle b.txt\nBBB\n#+end_src\n")
                target)
      (let ((results (devops-tangle-all (current-buffer))))
        (should (equal results (list (list "local" target 1)
                                     (list "local" target 1))))
        (should (file-exists-p (concat target "a.txt")))
        (should (file-exists-p (concat target "b.txt")))))))

(ert-deftest devops-tangle-all-inherited-tag-once-test ()
  "A child that inherits its parent's tag is tangled once, with the parent."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (srv)\n\n"
                        "* Parent\t\t:srv:\n"
                        "#+begin_src txt :tangle a.txt\na\n#+end_src\n"
                        "** Child\n"
                        "#+begin_src txt :tangle b.txt\nb\n#+end_src\n")
                target)
      (should (equal (devops-tangle-all (current-buffer))
                     (list (list "srv" target 2)))))))

(ert-deftest devops-tangle-all-repeated-tag-once-test ()
  "A child that repeats its parent's tag is still tangled only once."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (srv)\n\n"
                        "* Parent\t\t:srv:\n"
                        "#+begin_src txt :tangle a.txt\na\n#+end_src\n"
                        "** Child\t\t:srv:\n"
                        "#+begin_src txt :tangle b.txt\nb\n#+end_src\n")
                target)
      (should (equal (devops-tangle-all (current-buffer))
                     (list (list "srv" target 2)))))))

(ert-deftest devops-tangle-all-child-own-tag-test ()
  "A child's own extra tag tangles just the child to that target."
  (devops-test--with-local-target t1
    (devops-test--with-local-target t2
      (devops-test--with-org
          (format (concat "#+TARGET: %s (one)\n"
                          "#+TARGET: %s (two)\n\n"
                          "* Parent\t\t:one:\n"
                          "#+begin_src txt :tangle a.txt\na\n#+end_src\n"
                          "** Child\t\t:two:\n"
                          "#+begin_src txt :tangle b.txt\nb\n#+end_src\n")
                  t1 t2)
        (should (equal (devops-tangle-all (current-buffer))
                       (list (list "one" t1 2) (list "two" t2 1))))
        (should-not (file-exists-p (concat t2 "a.txt")))))))

(ert-deftest devops-tangle-all-filetags-test ()
  "A #+FILETAGS target tangles each top-level heading, once."
  (devops-test--with-local-target target
    (with-temp-buffer
      (insert (format (concat "#+FILETAGS: :srv:\n"
                              "#+TARGET: %s (srv)\n\n"
                              "* One\n"
                              "#+begin_src txt :tangle a.txt\na\n#+end_src\n"
                              "** Sub\n"
                              "#+begin_src txt :tangle c.txt\nc\n#+end_src\n"
                              "* Two\n"
                              "#+begin_src txt :tangle b.txt\nb\n#+end_src\n")
                      target))
      ;; After the text, so org reads #+FILETAGS.
      (org-mode)
      (should (equal (devops-tangle-all (current-buffer))
                     (list (list "srv" target 2) (list "srv" target 1)))))))

(ert-deftest devops-tangle-message-test ()
  "Interactive `devops-tangle' writes the file and reports it."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle out.txt\nhi\n#+end_src\n")
                target)
      (org-back-to-heading)
      (should (equal (devops-tangle)
                     (format "Tangled 1 file(s) to local (%s)" target)))
      (should (file-exists-p (concat target "out.txt"))))))

(defmacro devops-test--with-command-calls (calls-var &rest body)
  "Run BODY with CALLS-VAR collecting `devops-command-functions' calls.
Each call is (EVENT ALL VALUE ERROR), oldest first."
  (declare (indent 1))
  `(let* ((,calls-var nil)
          (devops-command-functions
           (list (lambda (&rest call)
                   (setq ,calls-var (append ,calls-var (list call)))))))
     ,@body))

(ert-deftest devops-command-functions-tangle-test ()
  "`devops-tangle' passes what it tangled to `devops-command-functions'."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle out.txt\nhi\n#+end_src\n")
                target)
      (org-back-to-heading)
      (let ((pos (point)))
        (devops-test--with-command-calls calls
          (devops-tangle)
          (should (equal calls `(("tangle" nil (("local" ,target 1)) nil))))
          (should (= (point) pos)))))))

(ert-deftest devops-command-functions-error-test ()
  "A command that fails passes its error, and still signals it."
  (devops-test--with-org "* Deploy\n"
    (org-back-to-heading)
    (devops-test--with-command-calls calls
      (should-error (devops-tangle) :type 'user-error)
      (should (equal (mapcar #'car calls) '("tangle")))
      (should-not (nth 2 (car calls)))
      (should (eq (car (nth 3 (car calls))) 'user-error)))))

(ert-deftest devops-command-functions-drift-test ()
  "`devops-drift' passes its entries, as `devops-drift-all' has them."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
                target)
      (org-back-to-heading)
      (devops-test--with-command-calls calls
        (unwind-protect
            (devops-drift t)
          (when-let* ((report (get-buffer "*Drift Report*")))
            (kill-buffer report)))
        (pcase-let ((`((,event ,all ,entries ,err)) calls))
          (should (equal event "drift"))
          (should (eq all t))
          (should (equal (mapcar (lambda (e) (alist-get :status e)) entries)
                         '(:missing)))
          (should-not err))))))

;;; Noninteractive commands, at a position

(ert-deftest devops-tangle-at-test ()
  "Tangle the heading at a position, which may be inside it."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle out.txt\nhi\n#+end_src\n\n"
                        "* Other\t\t:local:\n\n"
                        "#+begin_src txt :tangle other.txt\nho\n#+end_src\n")
                target)
      (let ((pos (save-excursion
                   (goto-char (point-min))
                   (search-forward "#+begin_src")
                   (point)))
            (here (point)))
        (should (equal (devops-tangle-at (current-buffer) pos)
                       (list (list "local" target 1))))
        (should (= (point) here))
        (should (file-exists-p (concat target "out.txt")))
        (should-not (file-exists-p (concat target "other.txt")))))))

(ert-deftest devops-tangle-at-no-target-test ()
  "A heading with no target is an error, as for `devops-tangle'."
  (devops-test--with-org "* Deploy\n"
    (should-error (devops-tangle-at (current-buffer) (point-min))
                  :type 'user-error)))

(defmacro devops-test--with-command-headings (calls-var &rest body)
  "Run BODY with CALLS-VAR collecting `devops-command-functions' calls.
Each call is (EVENT ALL HEADING VALUE ERROR), HEADING the title of the
heading point was on when the functions ran, or nil before the first."
  (declare (indent 1))
  `(let* ((,calls-var nil)
          (devops-command-functions
           (list (lambda (event all value err)
                   (let ((heading (save-excursion
                                    (and (ignore-errors (org-back-to-heading t))
                                         (org-get-heading t t t t)))))
                     (setq ,calls-var
                           (append ,calls-var
                                   (list (list event all heading value err)))))))))
     ,@body))

(ert-deftest devops-command-functions-noninteractive-tangle-test ()
  "The noninteractive tangles run `devops-command-functions' too.
Each runs them with point on the heading it tangled, so a logger reads
the heading the way it does after `devops-tangle'."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* One\t\t:local:\n"
                        ":PROPERTIES:\n:CUSTOM_ID: one\n:END:\n\n"
                        "#+begin_src txt :tangle a.txt\nA\n#+end_src\n\n"
                        "* Two\t\t:local:\n\n"
                        "#+begin_src txt :tangle b.txt\nB\n#+end_src\n")
                target)
      (let ((one `(("local" ,target 1)))
            (buf (current-buffer)))
        (devops-test--with-command-headings calls
          (devops-tangle-at buf (point-max))
          (devops-tangle-headline buf "One")
          (devops-tangle-custom-id buf "one")
          (devops-tangle-all buf)
          (should (equal (butlast calls)
                         `(("tangle" nil "Two" ,one nil)
                           ("tangle" nil "One" ,one nil)
                           ("tangle" nil "One" ,one nil))))
          (pcase-let ((`(,event ,all ,_heading ,value ,err) (car (last calls))))
            (should (equal event "tangle"))
            (should (eq all t))
            (should (equal value `(("local" ,target 1) ("local" ,target 1))))
            (should-not err)))))))

(ert-deftest devops-command-functions-noninteractive-error-test ()
  "A noninteractive tangle that fails passes its error, and signals it."
  (devops-test--with-org "* Deploy\n"
    (devops-test--with-command-calls calls
      (should-error (devops-tangle-headline (current-buffer) "Deploy")
                    :type 'user-error)
      (should (equal (mapcar #'car calls) '("tangle")))
      (should (eq (car (nth 3 (car calls))) 'user-error)))))

(ert-deftest devops-tangle-plan-heading-test ()
  "The plan for one heading lists each block it would tangle."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle etc/a.conf\nA\n#+end_src\n\n"
                        "#+begin_src txt\nnot tangled\n#+end_src\n\n"
                        "** Sub\n\n"
                        "#+begin_src txt :tangle /opt/b.txt\nB\n#+end_src\n\n"
                        "* Other\t\t:local:\n\n"
                        "#+begin_src txt :tangle c.txt\nC\n#+end_src\n")
                target)
      (let ((pos (save-excursion
                   (goto-char (point-min))
                   (search-forward "Deploy"))))
        (should (equal (devops-tangle-plan (current-buffer) pos)
                       `(((:tag . "local") (:target . ,target)
                          (:heading . "Deploy") (:path . "etc/a.conf")
                          (:file . ,(concat target "etc/a.conf")))
                         ((:tag . "local") (:target . ,target)
                          (:heading . "Sub") (:path . "/opt/b.txt")
                          (:file . "/opt/b.txt")))))))))

(ert-deftest devops-tangle-plan-all-test ()
  "With no position, the plan covers what `devops-tangle-all' tangles."
  (devops-test--with-local-target t1
    (devops-test--with-local-target t2
      (devops-test--with-org
          (format (concat "#+TARGET: %s (one)\n"
                          "#+TARGET: %s (two)\n\n"
                          "* Parent\t\t:one:\n"
                          "#+begin_src txt :tangle a.txt\na\n#+end_src\n"
                          "** Child\t\t:two:\n"
                          "#+begin_src txt :tangle b.txt\nb\n#+end_src\n"
                          "* Untagged\n"
                          "#+begin_src txt :tangle c.txt\nc\n#+end_src\n")
                  t1 t2)
        (let ((plan (devops-tangle-plan (current-buffer))))
          (should (equal (mapcar (lambda (e) (alist-get :file e)) plan)
                         (list (concat t1 "a.txt") (concat t1 "b.txt")
                               (concat t2 "b.txt"))))
          (should (equal (mapcar (lambda (e) (alist-get :tag e)) plan)
                         '("one" "one" "two")))
          ;; A dry run and a tangle can't disagree.
          (devops-tangle-all (current-buffer))
          (dolist (entry plan)
            (should (file-exists-p (alist-get :file entry)))))))))

(ert-deftest devops-tangle-plan-org-destination-test ()
  "Where a tangle keeps org's own file, so does the plan."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src sh :tangle yes\necho\n#+end_src\n\n"
                        "#+begin_src txt :tangle here.txt :target nil\nx\n#+end_src\n\n"
                        "#+begin_src txt :tangle /ssh:other:~/x.txt\nx\n#+end_src\n\n"
                        "#+begin_src txt :tangle no\nx\n#+end_src\n\n"
                        "* Skipped\t\t:local:\n\n"
                        "** COMMENT Commented\n\n"
                        "#+begin_src txt :tangle d.txt\nd\n#+end_src\n")
                target)
      (let ((buffer-file-name (expand-file-name "plan.org" target)))
        (should (equal (mapcar (lambda (e) (alist-get :file e))
                               (devops-tangle-plan (current-buffer)))
                       (list (expand-file-name "plan.sh" target)
                             (expand-file-name "here.txt" target)
                             "/ssh:other:~/x.txt")))))))

(defvar devops-test--plan-ran nil
  "Set by the blocks of `devops-tangle-plan-runs-nothing-test' if they run.")

(ert-deftest devops-tangle-plan-runs-nothing-test ()
  "The plan runs no block: no header value and no noweb reference."
  (let ((devops-test--plan-ran nil)
        (org-confirm-babel-evaluate nil))
    (devops-test--with-org
        (concat "#+TARGET: srv /srv/x/\n\n"
                "#+name: part\n"
                "#+begin_src emacs-lisp\n"
                "(setq devops-test--plan-ran t)\n"
                "#+end_src\n\n"
                "* Deploy\t\t:srv:\n\n"
                "#+begin_src txt :tangle a.txt :noweb yes "
                ":var v=(setq devops-test--plan-ran t)\n"
                "<<part()>>\n#+end_src\n")
      (let ((plan (devops-tangle-plan (current-buffer) (point-max))))
        (should-not devops-test--plan-ran)
        (should (equal plan '(((:tag . "srv") (:target . "/srv/x/")
                               (:heading . "Deploy") (:path . "a.txt")
                               (:file . "/srv/x/a.txt"))))))
      (should-not devops-test--plan-ran))))

(ert-deftest devops-tangle-plan-no-target-test ()
  "A heading with no target is an error, as for `devops-tangle'."
  (devops-test--with-org "* Deploy\n"
    (should-error (devops-tangle-plan (current-buffer) (point-min))
                  :type 'user-error)))

(ert-deftest devops-tangle-target-no-slash-test ()
  "A #+TARGET without a trailing slash still writes into that directory."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle out.txt\nhi\n#+end_src\n")
                ;; strip the trailing slash the helper added
                (directory-file-name target))
      (let ((results (devops-tangle-headline (current-buffer) "Deploy")))
        (should (equal results
                       (list (list "local" (directory-file-name target) 1))))
        (should (file-exists-p (concat target "out.txt")))))))

(ert-deftest devops-tangle-relative-target-test ()
  "A relative #+TARGET resolves against the source buffer's directory.
The actual tangling happens in a temp buffer; this guards that relative
targets land next to the org file rather than in the system temp dir."
  (devops-test--with-local-target target
    (devops-test--with-org
        (concat "#+TARGET: . (local)\n\n"
                "* Deploy\t\t:local:\n\n"
                "#+begin_src txt :tangle out.txt\nhi\n#+end_src\n")
      (setq default-directory target)
      (let ((results (devops-tangle-headline (current-buffer) "Deploy")))
        (should (equal results (list (list "local" "." 1))))
        (should (file-exists-p (concat target "out.txt")))))))

(ert-deftest devops-tangle-no-target-tag-test ()
  "Error when the current heading has no matching target tag."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n\n"
              "* Heading\t\t:unknown:\n\n"
              "#+begin_src sh :tangle foo.txt\n"
              "echo hi\n#+end_src\n")
    (org-back-to-heading)
    (should-error (devops-tangle) :type 'user-error)))

;;; Tangle paths

(ert-deftest devops--tangle-paths-test ()
  "Expand the current block's :tangle path against each target."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n\n"
              "* Deploy\t\t:t1:\n\n"
              "#+begin_src sh :tangle foo.txt\n"
              "echo hi\n#+end_src\n")
    (goto-char (point-min))
    (re-search-forward "begin_src")
    (should (equal (devops--tangle-paths) '("/srv/one/foo.txt")))))

(ert-deftest devops--tangle-paths-no-slash-target-test ()
  "Visit-path expansion inserts a separator for a slash-less target."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one (t1)\n\n"
              "* Deploy\t\t:t1:\n\n"
              "#+begin_src sh :tangle foo.txt\n"
              "echo hi\n#+end_src\n")
    (goto-char (point-min))
    (re-search-forward "begin_src")
    (should (equal (devops--tangle-paths) '("/srv/one/foo.txt")))))

;;; Multi-tag target selection

(ert-deftest devops--heading-target-dir-multi-test ()
  "With several matching tags, the completing-read choice wins."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n"
              "#+TARGET: /srv/two/ (t2)\n\n"
              "* Deploy\t\t:t1:t2:\n")
    (org-back-to-heading)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _) (cadr collection))))
      (should (equal (devops--heading-target-dir) "/srv/two/")))))

;;; Src block execution (README: blocks run at the heading's target)

(ert-deftest devops-execute-src-block-injects-dir-test ()
  "Executing a block under a target-tagged heading runs in the target dir."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Run\t\t:local:\n\n"
                        "#+begin_src sh\npwd\n#+end_src\n")
                target)
      (goto-char (point-min))
      (re-search-forward "begin_src")
      (let* ((org-confirm-babel-evaluate nil)
             (result (org-babel-execute-src-block)))
        (should (equal (file-name-as-directory (file-truename (org-trim result)))
                       (file-name-as-directory (file-truename target))))))))

(ert-deftest devops-execute-src-block-explicit-dir-wins-test ()
  "An explicit :dir on the block overrides the heading's target."
  (devops-test--with-local-target target
    (devops-test--with-local-target other
      (devops-test--with-org
          (format (concat "#+TARGET: %s (local)\n\n"
                          "* Run\t\t:local:\n\n"
                          "#+begin_src sh :dir %s\npwd\n#+end_src\n")
                  target other)
        (goto-char (point-min))
        (re-search-forward "begin_src")
        (let* ((org-confirm-babel-evaluate nil)
               (result (org-babel-execute-src-block)))
          (should (equal (file-name-as-directory (file-truename (org-trim result)))
                         (file-name-as-directory (file-truename other)))))))))

(ert-deftest devops-execute-src-block-explicit-dir-skips-prompt-test ()
  "With an explicit :dir, multiple target tags do not prompt for a target."
  (devops-test--with-local-target other
    (devops-test--with-org
        (format (concat "#+TARGET: /srv/one/ (t1)\n"
                        "#+TARGET: /srv/two/ (t2)\n\n"
                        "* Run\t\t:t1:t2:\n\n"
                        "#+begin_src sh :dir %s\npwd\n#+end_src\n")
                other)
      (goto-char (point-min))
      (re-search-forward "begin_src")
      (let ((org-confirm-babel-evaluate nil))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) (error "Should not prompt for a target"))))
          (should (equal (file-name-as-directory
                          (file-truename (org-trim (org-babel-execute-src-block))))
                         (file-name-as-directory (file-truename other)))))))))

(ert-deftest devops-execute-src-block-target-nil-runs-locally-test ()
  "`:target nil' opts the block out of the heading's target."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Run\t\t:local:\n\n"
                        "#+begin_src sh :target nil\npwd\n#+end_src\n")
                target)
      (goto-char (point-min))
      (re-search-forward "begin_src")
      (let* ((here default-directory)
             (org-confirm-babel-evaluate nil)
             (result (file-name-as-directory
                      (file-truename (org-trim (org-babel-execute-src-block))))))
        (should (equal result (file-name-as-directory (file-truename here))))
        (should-not (equal result
                           (file-name-as-directory (file-truename target))))))))

(ert-deftest devops-execute-src-block-target-nil-skips-prompt-test ()
  "With `:target nil', multiple target tags do not prompt for a target."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n"
              "#+TARGET: /srv/two/ (t2)\n\n"
              "* Run\t\t:t1:t2:\n\n"
              "#+begin_src sh :target nil\npwd\n#+end_src\n")
    (goto-char (point-min))
    (re-search-forward "begin_src")
    (let ((here default-directory)
          (org-confirm-babel-evaluate nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (error "Should not prompt for a target"))))
        (should (equal (file-name-as-directory
                        (file-truename (org-trim (org-babel-execute-src-block))))
                       (file-name-as-directory (file-truename here))))))))

(ert-deftest devops-execute-src-block-target-nil-from-property-test ()
  "`:target nil' works when inherited from a `header-args' property."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Run\t\t:local:\n"
                        ":PROPERTIES:\n"
                        ":header-args: :target nil\n"
                        ":END:\n\n"
                        "#+begin_src sh\npwd\n#+end_src\n")
                target)
      (goto-char (point-min))
      (re-search-forward "begin_src")
      (let ((here default-directory)
            (org-confirm-babel-evaluate nil))
        (should (equal (file-name-as-directory
                        (file-truename (org-trim (org-babel-execute-src-block))))
                       (file-name-as-directory (file-truename here))))))))

(ert-deftest devops-execute-src-block-unknown-target-errors-test ()
  "An unrecognized :target value errors rather than falling back to the tag."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Run\t\t:local:\n\n"
                        "#+begin_src sh :target elsewhere\npwd\n#+end_src\n")
                target)
      (goto-char (point-min))
      (re-search-forward "begin_src")
      (let ((org-confirm-babel-evaluate nil))
        (should-error (org-babel-execute-src-block) :type 'user-error)))))

;;; Async sessions (decision 2: async execution in per-target sessions)

(defun devops-test--executor-params (lang)
  "Execute the src block at point with `org-babel-execute:LANG' stubbed out.
Return the header arguments the executor was handed, so an injected
`:session' or `:async' can be read without starting a shell."
  (let ((fn (intern (concat "org-babel-execute:" lang)))
        (seen nil))
    (cl-letf (((symbol-function fn)
               (lambda (_body params) (setq seen params) "")))
      (let ((org-confirm-babel-evaluate nil))
        (org-babel-execute-src-block)))
    seen))

(defmacro devops-test--with-session-org (header &rest body)
  "Run BODY on a sh block carrying HEADER, under a heading tagged `:local:'."
  (declare (indent 1))
  `(devops-test--with-org
       (concat "#+TARGET: /srv/app/ (local)\n\n"
               "* Run\t\t:local:\n\n"
               "#+begin_src sh " ,header "\npwd\n#+end_src\n")
     (goto-char (point-min))
     (re-search-forward "begin_src")
     ,@body))

(ert-deftest devops-session-async-off-by-default-test ()
  "Without `devops-enable-session-async', no session or async is injected."
  (devops-test--with-session-org ""
    (let ((params (devops-test--executor-params "sh")))
      (should (equal (cdr (assq :dir params)) "/srv/app/"))
      (should (equal (cdr (assq :session params)) "none"))
      (should-not (assq :async params)))))

(ert-deftest devops-session-async-injects-session-and-async-test ()
  "With the option on, a block gets `:session devops:TAG TARGET' and `:async yes'."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ""
      (let ((params (devops-test--executor-params "sh")))
        (should (equal (cdr (assq :dir params)) "/srv/app/"))
        (should (equal (cdr (assq :session params)) "devops:/srv/app/"))
        (should (equal (cdr (assq :async params)) "yes"))))))

(ert-deftest devops-session-name-relative-target-test ()
  "A session is named by its target's directory, whatever the tag.
Two org files with the same relative #+TARGET in different directories
get different sessions, and `~' is expanded; TRAMP targets are left as is."
  (let ((default-directory "/srv/one/app/"))
    (should (equal (devops--session-name "..") "devops:/srv/one/"))
    (should (equal (devops--session-name ".") "devops:/srv/one/app/"))
    (should (equal (devops--session-name "/srv/one") "devops:/srv/one/"))
    (should (equal (devops--session-name "~/src")
                   (concat "devops:" (expand-file-name "~/src/"))))
    (should (equal (devops--session-name "/ssh:app@host:")
                   "devops:/ssh:app@host:")))
  (let ((default-directory "/srv/two/app/"))
    (should (equal (devops--session-name "..") "devops:/srv/two/"))))

;;; Session pool

(ert-deftest devops-session-two-tags-one-target-test ()
  "Two tags for the same target send their blocks to the same session."
  (let ((devops-enable-session-async t))
    (devops-test--with-org
        (concat "#+TARGET: /srv/app/ (web)
#+TARGET: /srv/app (api)

"
                "* Web\t\t:web:\n\n#+begin_src sh\npwd\n#+end_src\n\n"
                "* Api\t\t:api:\n\n#+begin_src sh\npwd\n#+end_src\n")
      (goto-char (point-min))
      (dolist (_ '(web api))
        (re-search-forward "begin_src")
        (should (equal (cdr (assq :session (devops-test--executor-params "sh")))
                       "devops:/srv/app/"))))))

(ert-deftest devops-session-name-slot-test ()
  "Slot 1 of a pool has the bare name; slot N adds \"<N>\"."
  (should (equal (devops--session-name "/srv/app/" 1)
                 "devops:/srv/app/"))
  (should (equal (devops--session-name "/srv/app/" 2)
                 "devops:/srv/app/<2>")))

(defconst devops-test--run-id "11111111-2222-3333-4444-555555555555"
  "The async run ID in the fake session transcripts below.")

(defun devops-test--sent (id)
  "Return what ob-shell sends a session for the run ID of `echo hi'."
  (format (concat "echo 'ob_comint_async_shell_start_%s'\n"
                  "echo hi\n"
                  "echo 'ob_comint_async_shell_end_%s'\n")
          id id))

(defun devops-test--printed (id)
  "Return what a session prints for the run ID of `echo hi'."
  (format (concat "ob_comint_async_shell_start_%s\n"
                  "hi\n"
                  "ob_comint_async_shell_end_%s\n$ ")
          id id))

(defmacro devops-test--with-sessions (sessions &rest body)
  "Run BODY with fake session buffers, removed afterwards.
SESSIONS is a list of (NAME TEXT): a buffer NAME holding TEXT, with a
live process the way a session has one.  TEXT nil makes the buffer
without a process."
  (declare (indent 1))
  `(let ((bufs nil))
     (unwind-protect
         (progn
           (pcase-dolist (`(,name ,text) ,sessions)
             (let ((buf (get-buffer-create name)))
               (push buf bufs)
               (when text
                 (with-current-buffer buf
                   (insert text)
                   (set-process-query-on-exit-flag
                    (start-process "devops-test" buf "cat") nil)))))
           ,@body)
       (let ((kill-buffer-query-functions nil))
         (dolist (buf bufs)
           (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest devops-session-busy-p-test ()
  "A session is busy from the moment a run is sent until it prints its end."
  (let ((id devops-test--run-id)
        (name "devops-test-session"))
    (should-not (devops--session-busy-p name))
    (devops-test--with-sessions `((,name ,(devops-test--sent id)))
      (should (devops--session-busy-p name)))
    (devops-test--with-sessions
        `((,name ,(concat (devops-test--sent id)
                          "ob_comint_async_shell_start_" id "\n")))
      (should (devops--session-busy-p name)))
    (devops-test--with-sessions
        `((,name ,(concat (devops-test--sent id) (devops-test--printed id))))
      (should-not (devops--session-busy-p name)))))

(ert-deftest devops-session-busy-p-latest-run-test ()
  "Only the latest run counts, finished runs before it do not."
  (let ((name "devops-test-session")
        (other "aaaaaaaa-2222-3333-4444-555555555555"))
    (devops-test--with-sessions
        `((,name ,(concat (devops-test--sent other)
                          (devops-test--printed other)
                          (devops-test--sent devops-test--run-id))))
      (should (devops--session-busy-p name)))))

(ert-deftest devops-session-busy-p-python-test ()
  "ob-python's markers count too; its input never shows in the session."
  (let ((name "devops-test-session")
        (id devops-test--run-id))
    (devops-test--with-sessions
        `((,name ,(format "ob_comint_async_python_start_%s\n" id)))
      (should (devops--session-busy-p name)))
    (devops-test--with-sessions
        `((,name ,(format (concat "ob_comint_async_python_start_%s\nhi\n"
                                  "ob_comint_async_python_end_%s\n>>> ")
                          id id)))
      (should-not (devops--session-busy-p name)))))

(ert-deftest devops-session-busy-p-dead-process-test ()
  "A session whose process has died is not busy, whatever it shows."
  (let ((name "devops-test-session"))
    (devops-test--with-sessions `((,name nil))
      (with-current-buffer name
        (insert (devops-test--sent devops-test--run-id)))
      (should-not (devops--session-busy-p name)))))

(ert-deftest devops-pool-session-test ()
  "A block gets the first idle slot, and an error when all are busy."
  (let ((devops-session-pool-size 2)
        (busy (devops-test--sent devops-test--run-id))
        (one "devops:/srv/app/")
        (two "devops:/srv/app/<2>"))
    (should (equal (devops--pool-session "/srv/app/") one))
    (devops-test--with-sessions `((,one ,busy))
      (should (equal (devops--pool-session "/srv/app/") two)))
    (devops-test--with-sessions `((,one ,busy) (,two ,busy))
      (should-error (devops--pool-session "/srv/app/")
                    :type 'user-error))
    (devops-test--with-sessions `((,one "$ ") (,two ,busy))
      (should (equal (devops--pool-session "/srv/app/") one)))
    (let ((devops-session-pool-size 1))
      (devops-test--with-sessions `((,one ,busy))
        (should-error (devops--pool-session "/srv/app/")
                      :type 'user-error)))))

(ert-deftest devops-session-async-injects-idle-slot-test ()
  "With the first session busy, a block is sent to the second."
  (let ((devops-enable-session-async t))
    (devops-test--with-sessions
        `(("devops:/srv/app/" ,(devops-test--sent devops-test--run-id)))
      (devops-test--with-session-org ""
        (should (equal (cdr (assq :session (devops-test--executor-params "sh")))
                       "devops:/srv/app/<2>"))))))

(ert-deftest devops-session-async-explicit-session-wins-test ()
  "A `:session' on the block is not overwritten by the tag's session."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ":session other"
      (let ((params (devops-test--executor-params "sh")))
        (should (equal (cdr (assq :session params)) "other"))
        (should (equal (cdr (assq :async params)) "yes"))))))

(ert-deftest devops-session-async-session-none-test ()
  "`:session none' opts a block out of both the session and async."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ":session none"
      (let ((params (devops-test--executor-params "sh")))
        (should (equal (cdr (assq :session params)) "none"))
        (should-not (assq :async params))))))

(ert-deftest devops-session-async-explicit-async-no-test ()
  "`:async no' runs one block synchronously while keeping its session."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ":async no"
      (let ((params (devops-test--executor-params "sh")))
        (should (equal (cdr (assq :session params)) "devops:/srv/app/"))
        (should (equal (cdr (assq :async params)) "no"))))))

(ert-deftest devops-session-async-results-value-stays-sync-test ()
  "A shell block with `:results value' gets :dir but no session or async.
Under `:async' ob-shell returns the whole output rather than the exit
status the block asked for; see `devops--shell-value-p'."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ":results value"
      (let ((params (devops-test--executor-params "sh")))
        (should (equal (cdr (assq :dir params)) "/srv/app/"))
        (should (equal (cdr (assq :session params)) "none"))
        (should-not (assq :async params))))))

(ert-deftest devops-session-async-results-output-injects-test ()
  "A shell block with `:results output' still gets its session and async."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ":results output"
      (let ((params (devops-test--executor-params "sh")))
        (should (equal (cdr (assq :session params)) "devops:/srv/app/"))
        (should (equal (cdr (assq :async params)) "yes"))))))

(ert-deftest devops-session-async-default-results-follow-ob-shell-test ()
  "A bare `:results replace' is value or output as ob-shell decides.
`org-babel-shell-results-defaults-to-output' makes a shell block's default
result its output; off, the default is its exit status and the block
stays synchronous."
  (let ((devops-enable-session-async t))
    (let ((org-babel-shell-results-defaults-to-output t))
      (devops-test--with-session-org ""
        (should (equal (cdr (assq :async (devops-test--executor-params "sh")))
                       "yes"))))
    (let ((org-babel-shell-results-defaults-to-output nil))
      (devops-test--with-session-org ""
        (should-not (assq :async (devops-test--executor-params "sh")))))))

(ert-deftest devops--shell-value-p-test ()
  "Only shell languages have an exit-status result to protect."
  (should (devops--shell-value-p "sh" nil '((:result-params "value"))))
  (should (devops--shell-value-p "bash" '((:results . "value")) nil))
  (should (devops--shell-value-p "shell" '((:result-params "value" "replace"))
                                 nil))
  (should (devops--shell-value-p "sh" nil '((:results . "value replace"))))
  (should-not (devops--shell-value-p "sh" nil '((:result-params "output"))))
  (should-not (devops--shell-value-p "sh" nil '((:results . "output"))))
  (should-not (devops--shell-value-p "python" nil '((:result-params "value"))))
  (let ((org-babel-shell-results-defaults-to-output t))
    (should-not (devops--shell-value-p "sh" nil '((:result-params "replace")))))
  (let ((org-babel-shell-results-defaults-to-output nil))
    (should (devops--shell-value-p "sh" nil '((:result-params "replace"))))))

(ert-deftest devops-session-async-from-property-test ()
  "A `:session' inherited from a `header-args' property counts as explicit."
  (let ((devops-enable-session-async t))
    (devops-test--with-org
        (concat "#+TARGET: /srv/app/ (local)\n\n"
                "* Run\t\t:local:\n"
                ":PROPERTIES:\n"
                ":header-args: :session other\n"
                ":END:\n\n"
                "#+begin_src sh\npwd\n#+end_src\n")
      (goto-char (point-min))
      (re-search-forward "begin_src")
      (should (equal (cdr (assq :session (devops-test--executor-params "sh")))
                     "other")))))

(ert-deftest devops-session-async-language-restricted-test ()
  "Languages outside `devops-async-session-languages' get :dir and nothing else."
  (let ((devops-enable-session-async t))
    (devops-test--with-org
        (concat "#+TARGET: /srv/app/ (local)\n\n"
                "* Run\t\t:local:\n\n"
                "#+begin_src emacs-lisp\n\"hi\"\n#+end_src\n")
      (goto-char (point-min))
      (re-search-forward "begin_src")
      (let ((params (devops-test--executor-params "emacs-lisp")))
        (should (equal (cdr (assq :dir params)) "/srv/app/"))
        (should (equal (cdr (assq :session params)) "none"))
        (should-not (assq :async params))))))

(ert-deftest devops-session-async-explicit-dir-test ()
  "A block that names its own :dir gets no session either."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ":dir /srv/other/"
      (let ((params (devops-test--executor-params "sh")))
        (should (equal (cdr (assq :dir params)) "/srv/other/"))
        (should (equal (cdr (assq :session params)) "none"))
        (should-not (assq :async params))))))

(ert-deftest devops-session-async-target-nil-test ()
  "`:target nil' opts a block out of the session along with the target."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ":target nil"
      (let ((params (devops-test--executor-params "sh")))
        (should-not (assq :dir params))
        (should (equal (cdr (assq :session params)) "none"))
        (should-not (assq :async params))))))

(ert-deftest devops-with-sync-inhibits-async-test ()
  "`devops-with-sync' suppresses injection even with the option on."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ""
      (let ((params (devops-with-sync (devops-test--executor-params "sh"))))
        (should (equal (cdr (assq :dir params)) "/srv/app/"))
        (should (equal (cdr (assq :session params)) "none"))
        (should-not (assq :async params))))))

(ert-deftest devops-session-async-tangle-noweb-test ()
  "Tangling resolves an executing noweb reference to output, not a placeholder.
Under `:async' the return value of a block is a UUID, which is what would
land in the tangled file on the server."
  (let ((devops-enable-session-async t))
    (devops-test--with-local-target target
      (devops-test--with-org
          (format (concat "#+TARGET: %s (local)\n\n"
                          "* Deploy\t\t:local:\n\n"
                          "#+name: SECRET\n"
                          "#+begin_src sh\nprintf s3cret\n#+end_src\n\n"
                          "#+begin_src yaml :tangle config.yaml :noweb yes\n"
                          "api-key: <<SECRET()>>\n#+end_src\n")
                  target)
        (let ((org-confirm-babel-evaluate nil))
          (devops-tangle-headline (current-buffer) "Deploy"))
        (with-temp-buffer
          (insert-file-contents (concat target "config.yaml"))
          (should (search-forward "api-key: s3cret" nil t)))))))

(ert-deftest devops-session-async-executes-in-session-test ()
  "A block returns a placeholder, then its output arrives from the session.
The end-to-end path: the heading's tag names a shell session, the block
runs there at the target's directory, and `org-babel-comint-async-filter'
replaces the placeholder in the buffer when the command finishes."
  (let ((devops-enable-session-async t))
    (devops-test--with-local-target target
      (let ((session (devops--session-name target)))
        (unwind-protect
            (devops-test--with-org
                (format (concat "#+TARGET: %s (local)\n\n"
                                "* Run\t\t:local:\n\n"
                                "#+begin_src sh\npwd\n#+end_src\n")
                        target)
              (goto-char (point-min))
              (re-search-forward "begin_src")
              (let* ((org-confirm-babel-evaluate nil)
                     (uuid (org-babel-execute-src-block))
                     (deadline (+ (float-time) 30)))
                (should (get-buffer session))
                (should (string-match-p "\\`[0-9a-f-]+\\'" uuid))
                (while (and (< (float-time) deadline)
                            (save-excursion
                              (goto-char (point-min))
                              (search-forward uuid nil t)))
                  (accept-process-output nil 0.2))
                (goto-char (point-min))
                (should-not (search-forward uuid nil t))
                (should (re-search-forward "^: \\(.+\\)$" nil t))
                (should (equal (file-name-as-directory
                                (file-truename (org-trim (match-string 1))))
                               (file-name-as-directory (file-truename target))))))
          (when-let* ((buf (get-buffer session)))
            (let ((kill-buffer-query-functions nil))
              (kill-buffer buf))))))))

(ert-deftest devops-session-async-stdin-test ()
  "A command that reads its standard input does not take the end marker.
ob-comint types the echo of the marker after the body, where `head' would
read it as its input: the marker was never printed, and the block kept
its placeholder.  A `cd' in the body still holds for its next line."
  (let ((devops-enable-session-async t))
    (devops-test--with-local-target target
      (let ((session (devops--session-name target)))
        (unwind-protect
            (devops-test--with-org
                (format (concat "#+TARGET: %s (local)\n\n"
                                "* Run\t\t:local:\n\n"
                                "#+begin_src sh :results output\n"
                                "mkdir sub\ncd sub\n"
                                "head -n 1\necho in $(basename $PWD)\n"
                                "#+end_src\n")
                        target)
              (goto-char (point-min))
              (re-search-forward "begin_src")
              (let* ((org-confirm-babel-evaluate nil)
                     (uuid (org-babel-execute-src-block))
                     (deadline (+ (float-time) 30)))
                (while (and (< (float-time) deadline)
                            (save-excursion
                              (goto-char (point-min))
                              (search-forward uuid nil t)))
                  (accept-process-output nil 0.2))
                (goto-char (point-min))
                (should-not (search-forward uuid nil t))
                (should (re-search-forward "^: in sub$" nil t))
                (should-not (devops--session-busy-p session))))
          (when-let* ((buf (get-buffer session)))
            (let ((kill-buffer-query-functions nil))
              (kill-buffer buf))))))))

(ert-deftest devops-detach-stdin-test ()
  "Only an async session block on a target has its body wrapped."
  (let ((async '((:async . "yes") (:session . "s")))
        (sync '((:session . "s"))))
    (let ((devops--block-target '("local" . "/srv/app/")))
      (should (equal (devops--detach-stdin (list "s" "ls\n" async nil nil))
                     (list "s" "{ :\nls\n} </dev/null" async nil nil)))
      (should (equal (devops--detach-stdin (list "s" "ls" sync))
                     (list "s" "ls" sync)))
      (should (equal (devops--detach-stdin (list nil "ls" async))
                     (list nil "ls" async))))
    (should (equal (devops--detach-stdin (list "s" "ls" async))
                   (list "s" "ls" async)))))

(ert-deftest devops-session-async-parallel-blocks-test ()
  "Two blocks run at once go to two sessions, and each gets its own output.
Sent to one shell, the second block's input landed inside the first
block's markers: the first result showed it, and the second kept its
placeholder."
  (let ((devops-enable-session-async t)
        (devops-session-pool-size 2))
    (devops-test--with-local-target target
      (unwind-protect
          (devops-test--with-org
              (format (concat "#+TARGET: %s (local)\n\n"
                              "* Run\t\t:local:\n\n"
                              "#+begin_src sh\nsleep 1 && echo one\n#+end_src\n\n"
                              "#+begin_src sh\necho two\n#+end_src\n")
                      target)
            (let ((org-confirm-babel-evaluate nil)
                  (deadline (+ (float-time) 30))
                  uuids)
              (goto-char (point-min))
              (dolist (_ '(1 2))
                (re-search-forward "begin_src")
                (push (org-babel-execute-src-block) uuids))
              (should (get-buffer (devops--session-name target 2)))
              (while (and (< (float-time) deadline)
                          (seq-some (lambda (uuid)
                                      (save-excursion
                                        (goto-char (point-min))
                                        (search-forward uuid nil t)))
                                    uuids))
                (accept-process-output nil 0.2))
              (goto-char (point-min))
              (dolist (want '("one" "two"))
                (should (re-search-forward "^#\\+RESULTS:\n: \\(.*\\)$" nil t))
                (should (equal (match-string 1) want)))))
        (let ((kill-buffer-query-functions nil))
          (mapc #'kill-buffer (devops--pool-buffers target)))))))

(ert-deftest devops-session-async-var-reference-test ()
  "A `:var' naming another block gets that block's output, not a placeholder.
`org-babel-ref-resolve' executes the named block through
`org-babel-execute-src-block', which the advice turns async, so the
variable is bound to a UUID and the calling block prints it (issue #14).
Which wrong answer lands in the buffer depends on timing: \"hi UUID\"
when the reference's output arrives first, or the reference's own output
when it arrives second and `org-babel-comint-async-filter' finds its
UUID inside the caller's freshly inserted result."
  (let ((devops-enable-session-async t))
    (devops-test--with-local-target target
      (unwind-protect
          (devops-test--with-org
              (format (concat "#+TARGET: %s (local)\n\n"
                              "* Run\t\t:local:\n\n"
                              "#+name: name\n"
                              "#+begin_src sh :results output\necho Kyle\n#+end_src\n\n"
                              "#+begin_src sh :var NAME=name\necho \"hi $NAME\"\n#+end_src\n")
                      target)
            (goto-char (point-min))
            (re-search-forward "begin_src sh :var")
            (let* ((org-confirm-babel-evaluate nil)
                   (uuid (org-babel-execute-src-block))
                   (deadline (+ (float-time) 30)))
              (should (string-match-p "\\`[0-9a-f-]+\\'" uuid))
              (while (and (< (float-time) deadline)
                          (save-excursion
                            (goto-char (point-min))
                            (search-forward uuid nil t)))
                (accept-process-output nil 0.2))
              (goto-char (point-min))
              (should-not (search-forward uuid nil t))
              (goto-char (point-min))
              (re-search-forward "begin_src sh :var")
              (should (re-search-forward "^: \\(.+\\)$" nil t))
              (should (equal (org-trim (match-string 1)) "hi Kyle"))))
        (when-let* ((buf (get-buffer "devops:/srv/app/")))
          (let ((kill-buffer-query-functions nil))
            (kill-buffer buf)))))))

(ert-deftest devops-session-async-call-reference-test ()
  "A `#+call:' whose argument names a block gets its output, not a placeholder.
The call line itself runs async, and its result is inserted when it
arrives.  Resolving `name=name' goes through `org-babel-ref-resolve' and executes the `name' block with
point on it, where the advice injects `:async'.  The same happens when
the called block's own `:var' names a block that the call does not
override (issue #14)."
  (let ((devops-enable-session-async t))
    (devops-test--with-local-target target
      (unwind-protect
          (devops-test--with-org
              (format (concat "#+TARGET: %s (local)\n\n"
                              "* Run\t\t:local:\n\n"
                              "#+name: name\n"
                              "#+begin_src sh :results output\necho Kyle\n#+end_src\n\n"
                              "#+name: say-hi\n"
                              "#+begin_src sh :var NAME=\"World\" :results output\n"
                              "echo \"hi $NAME\"\n#+end_src\n\n"
                              "#+call: say-hi(NAME=name)\n")
                      target)
            (goto-char (point-min))
            (re-search-forward "^#\\+call")
            (let ((org-confirm-babel-evaluate nil)
                  (deadline (+ (float-time) 30)))
              (org-ctrl-c-ctrl-c)
              (while (and (< (float-time) deadline)
                          (not (save-excursion
                                 (goto-char (point-min))
                                 (re-search-forward "^: hi Kyle$" nil t))))
                (accept-process-output nil 0.2))
              (goto-char (point-min))
              (should (re-search-forward "^: hi Kyle$" nil t))))
        (when-let* ((buf (get-buffer "devops:/srv/app/")))
          (let ((kill-buffer-query-functions nil))
            (kill-buffer buf)))))))

(ert-deftest devops-session-async-call-line-test ()
  "A bare `#+call:' runs async on the target, and its result reaches the buffer.
Org looks for the owner of an async UUID among src blocks only, so the
placeholder of a call line stayed for good."
  (let ((devops-enable-session-async t))
    (devops-test--with-local-target target
      (unwind-protect
          (devops-test--with-org
              (format (concat "#+TARGET: %s (local)\n\n"
                              "* Run\t\t:local:\n\n"
                              "#+name: say\n"
                              "#+begin_src sh :results output\necho async-call\n#+end_src\n\n"
                              "#+call: say()\n")
                      target)
            (goto-char (point-min))
            (re-search-forward "^#\\+call")
            (let ((org-confirm-babel-evaluate nil)
                  (deadline (+ (float-time) 30)))
              (org-ctrl-c-ctrl-c)
              (should (get-buffer (devops--session-name target)))
              (while (and (< (float-time) deadline)
                          (not (save-excursion
                                 (goto-char (point-min))
                                 (re-search-forward "^: async-call$" nil t))))
                (accept-process-output nil 0.2))
              (goto-char (point-min))
              (should (re-search-forward "^: async-call$" nil t))
              (goto-char (point-min))
              (should (re-search-forward "^#\\+RESULTS:" nil t))))
        (let ((kill-buffer-query-functions nil))
          (mapc #'kill-buffer (devops--pool-buffers target)))))))

;; A library of tools has no block in the buffer to read headers from.
(defun devops-test--tool-call-cells (tool call &optional props)
  "Return the headers injected for CALL of the :TOOLS: block TOOL.
PROPS is extra text for the heading's property drawer."
  (let ((file (make-temp-file "devops-tools" nil ".org" tool))
        (was devops-lob-mode)
        (devops-enable-session-async t)
        seen)
    (unwind-protect
        (devops-test--with-local-target target
          (devops-test--with-org
              (format "#+TARGET: %s (local)\n\n* Run :local:\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n%s:END:\n\n%s\n"
                      target file (or props "") call)
            (devops-lob-mode 1)
            (goto-char (point-min))
            (re-search-forward "^#\\+call")
            (forward-line 0)
            (let ((info (org-babel-lob-get-info)))
              (setq seen (nth 2 (devops--inject-header-args
                                 (list nil info nil)
                                 (cons "local" target)))))))
      (unless was (devops-lob-mode -1))
      (delete-file file))
    (list (cdr (assq :session seen)) (cdr (assq :async seen)))))

(ert-deftest devops-session-async-tool-call-headers-test ()
  "A call of a :TOOLS: block gets a session unless someone wrote `:session'."
  (let ((bare "#+name: t\n#+begin_src sh\necho x\n#+end_src\n")
        (none "#+name: t\n#+begin_src sh :session none\necho x\n#+end_src\n"))
    (pcase-let ((`(,session ,async)
                 (devops-test--tool-call-cells bare "#+call: t()")))
      (should (string-prefix-p "devops:" session))
      (should (equal async "yes")))
    (dolist (case `((,none "#+call: t()")
                    (,bare "#+call: t() :session none")
                    (,bare "#+call: t[:session none]()")
                    (,bare "#+call: t()" ":header-args: :session none\n")))
      (should (equal (apply #'devops-test--tool-call-cells case)
                     '(nil nil))))))

(ert-deftest devops-session-async-tool-call-test ()
  "A bare call of a :TOOLS: block returns at once; its result arrives later."
  (let ((devops-enable-session-async t)
        (was devops-lob-mode)
        (file (make-temp-file
               "devops-tools" nil ".org"
               "#+name: nap\n#+begin_src sh\nsleep 1 && echo overslept\n#+end_src\n")))
    (devops-test--with-local-target target
      (unwind-protect
          (devops-test--with-org
              (format "#+TARGET: %s (local)\n\n* Run :local:\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n:END:\n\n#+call: nap()\n"
                      target file)
            (devops-lob-mode 1)
            (goto-char (point-min))
            (re-search-forward "^#\\+call")
            (let ((org-confirm-babel-evaluate nil)
                  (deadline (+ (float-time) 30))
                  (done (lambda ()
                          (save-excursion
                            (goto-char (point-min))
                            (re-search-forward "^: overslept$" nil t)))))
              (org-ctrl-c-ctrl-c)
              (should-not (funcall done))
              (while (and (< (float-time) deadline) (not (funcall done)))
                (accept-process-output nil 0.2))
              (should (funcall done))
              ;; The placeholder is gone: the result is all there is.
              (goto-char (point-min))
              (re-search-forward "^#\\+RESULTS:.*\n")
              (should (equal (string-trim (buffer-substring (point) (point-max)))
                             ": overslept"))))
        (unless was (devops-lob-mode -1))
        (delete-file file)
        (let ((kill-buffer-query-functions nil))
          (mapc #'kill-buffer (devops--pool-buffers target)))))))

(ert-deftest devops-goto-session-test ()
  "`devops-goto-session' pops to the heading's session buffer."
  (let ((devops-enable-session-async t)
        (buf (get-buffer-create "devops:/srv/app/")))
    (unwind-protect
        (devops-test--with-session-org ""
          (save-window-excursion
            (devops-goto-session)
            (should (eq (current-buffer) buf))))
      (kill-buffer buf))))

(ert-deftest devops-goto-session-pool-test ()
  "With several sessions, `devops-goto-session' reads one, a busy one first."
  (let ((devops-enable-session-async t)
        (default nil))
    (devops-test--with-sessions
        `(("devops:/srv/app/" "$ ")
          ("devops:/srv/app/<2>" ,(devops-test--sent devops-test--run-id))
          ("devops:/srv/other/" "$ "))
      (devops-test--with-session-org ""
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt names &rest args)
                     (should (equal names '("devops:/srv/app/"
                                            "devops:/srv/app/<2>")))
                     (setq default (nth 4 args))
                     (car names))))
          (save-window-excursion
            (devops-goto-session)
            (should (equal (buffer-name) "devops:/srv/app/"))))
        (should (equal default "devops:/srv/app/<2>"))))))

(ert-deftest devops-goto-session-without-buffer-errors-test ()
  "`devops-goto-session' says so when the session has not been started."
  (let ((devops-enable-session-async t))
    (devops-test--with-session-org ""
      (should-error (devops-goto-session) :type 'user-error))))

(ert-deftest devops-restart-session-test ()
  "`devops-restart-session' kills every session in the heading's pool."
  (let ((devops-enable-session-async t))
    (devops-test--with-sessions '(("devops:/srv/app/" "$ ")
                                  ("devops:/srv/app/<2>" "$ ")
                                  ("devops:/srv/other/" "$ "))
      (devops-test--with-session-org ""
        (devops-restart-session))
      (should-not (get-buffer "devops:/srv/app/"))
      (should-not (get-buffer "devops:/srv/app/<2>"))
      (should (get-buffer "devops:/srv/other/")))))

(ert-deftest devops-session-no-target-errors-test ()
  "The session commands error on a heading with no target tag."
  (devops-test--with-org
      (concat "#+TARGET: /srv/app/ (local)\n\n"
              "* Run\n\n"
              "#+begin_src sh\npwd\n#+end_src\n")
    (goto-char (point-min))
    (re-search-forward "begin_src")
    (should-error (devops-goto-session) :type 'user-error)
    (should-error (devops-restart-session) :type 'user-error)))

(ert-deftest devops-target-sessions-test ()
  "The live sessions of a pool by slot, else the first slot's name."
  (should (equal (devops-target-sessions "/srv/app/") '("devops:/srv/app/")))
  (devops-test--with-sessions '(("devops:/srv/app/<2>" "")
                                ("devops:/srv/app/" ""))
    (should (equal (devops-target-sessions "/srv/app/")
                   '("devops:/srv/app/" "devops:/srv/app/<2>")))))

(ert-deftest devops-user-run-p-test ()
  "Not inside `devops-with-sync'."
  (should (devops-user-run-p))
  (should-not (devops-with-sync (devops-user-run-p))))

;;; Multi-target tangling (README: same file to several servers)

(ert-deftest devops-tangle-multi-target-test ()
  "One heading tagged for two targets tangles the file to both."
  (devops-test--with-local-target t1
    (devops-test--with-local-target t2
      (devops-test--with-org
          (format (concat "#+TARGET: %s (s1)\n"
                          "#+TARGET: %s (s2)\n\n"
                          "* Deploy\t\t:s1:s2:\n\n"
                          "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
                  t1 t2)
        (let ((results (devops-tangle-headline (current-buffer) "Deploy")))
          (should (equal results (list (list "s1" t1 1)
                                       (list "s2" t2 1))))
          (should (file-exists-p (concat t1 "foo.txt")))
          (should (file-exists-p (concat t2 "foo.txt"))))))))

(ert-deftest devops-tangle-absolute-path-escapes-target-dir-test ()
  "An absolute :tangle path is not nested under a directory target."
  (devops-test--with-local-target target
    (devops-test--with-local-target elsewhere
      (devops-test--with-org
          (format (concat "#+TARGET: %s (local)\n\n"
                          "* Deploy\t\t:local:\n\n"
                          "#+begin_src txt :tangle %sapp.conf\n"
                          "key=val\n#+end_src\n")
                  target elsewhere)
        (devops-tangle-headline (current-buffer) "Deploy")
        (should (file-exists-p (concat elsewhere "app.conf")))
        ;; Not TARGET + ELSEWHERE glued together.
        (should-not (file-exists-p
                     (concat target (substring elsewhere 1) "app.conf")))))))

(ert-deftest devops-tangle-subdirectory-test ()
  "A relative subdirectory lands under the target, spelled either way."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle conf/a.txt :mkdirp yes\n"
                        "a\n#+end_src\n\n"
                        "#+begin_src txt :tangle ./conf/b.txt :mkdirp yes\n"
                        "b\n#+end_src\n")
                target)
      (devops-tangle-headline (current-buffer) "Deploy")
      (should (file-exists-p (concat target "conf/a.txt")))
      (should (file-exists-p (concat target "conf/b.txt"))))))

(ert-deftest devops-tangle-target-nil-tangles-locally-test ()
  "`:target nil' tangles beside the org file, leaving the target alone."
  (devops-test--with-local-target target
    (devops-test--with-local-target here
      (devops-test--with-org
          (format (concat "#+TARGET: %s (local)\n\n"
                          "* Deploy\t\t:local:\n\n"
                          "#+begin_src txt :tangle remote.txt\n"
                          "to the server\n#+end_src\n\n"
                          "#+begin_src txt :target nil :tangle local.txt\n"
                          "stays here\n#+end_src\n")
                  target)
        (let ((default-directory here))
          (devops-tangle-headline (current-buffer) "Deploy"))
        (should (file-exists-p (concat target "remote.txt")))
        (should (file-exists-p (concat here "local.txt")))
        ;; The opted-out block is not pushed to the target...
        (should-not (file-exists-p (concat target "local.txt")))
        ;; ...and the targeted one is not left behind locally.
        (should-not (file-exists-p (concat here "remote.txt")))))))

(ert-deftest devops-tangle-paths-target-nil-test ()
  "`devops--tangle-paths' names one local file for an opted-out block."
  (devops-test--with-org
      (concat "#+TARGET: /srv/one/ (t1)\n"
              "#+TARGET: /srv/two/ (t2)\n\n"
              "* Deploy\t\t:t1:t2:\n\n"
              "#+begin_src txt :target nil :tangle foo.txt\nhi\n#+end_src\n")
    (goto-char (point-min))
    (re-search-forward "begin_src")
    (should (equal (devops--tangle-paths)
                   (list (expand-file-name "foo.txt"))))))

;;; Noweb (README: secrets via <<NAME()>>)

(ert-deftest devops-tangle-noweb-executes-block-test ()
  "Noweb <<NAME()>> executes the named block during tangling."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+name: SECRET\n"
                        "#+begin_src emacs-lisp\n\"s3cret\"\n#+end_src\n\n"
                        "#+begin_src yaml :tangle config.yaml :noweb yes\n"
                        "api-key: <<SECRET()>>\n#+end_src\n")
                target)
      (let ((org-confirm-babel-evaluate nil))
        (devops-tangle-headline (current-buffer) "Deploy"))
      (with-temp-buffer
        (insert-file-contents (concat target "config.yaml"))
        (should (search-forward "api-key: s3cret" nil t))))))

;;; Src block introspection

(ert-deftest devops-src-block-env-vars-test ()
  "Collect :var params as (NAME . VALUE) pairs."
  (devops-test--with-org
      (concat "* H\n\n"
              "#+begin_src sh :var name=\"val\" :var n=3\n"
              "echo $name\n#+end_src\n")
    (goto-char (point-min))
    (re-search-forward "begin_src")
    (let ((vars (devops-src-block-env-vars)))
      (should (= 2 (length vars)))
      (should (equal (assoc "name" vars) '("name" . "val")))
      (should (equal (assoc "n" vars) '("n" . 3))))))

(ert-deftest devops--src-block-body-test ()
  "Return the trimmed body of the block at point."
  (devops-test--with-org
      "* H\n\n#+begin_src sh\n  echo hi\n#+end_src\n"
    (goto-char (point-min))
    (re-search-forward "begin_src")
    (should (equal (devops--src-block-body) "echo hi"))))

;;; Terminal command construction (README: devops-open-terminal-dwim)

(ert-deftest devops--ghostty-command-local-test ()
  "Local dir opens ghostty with a working directory."
  (should (equal (devops--ghostty-command "/tmp/work/")
                 '("ghostty" "--working-directory=/tmp/work/"))))

(ert-deftest devops--ghostty-command-local-env-test ()
  "Local dir with env vars exports them before the shell."
  (should (equal (devops--ghostty-command "/tmp/work/" '(("FOO" . "bar")))
                 '("ghostty" "--working-directory=/tmp/work/"
                   "-e" "bash" "-c" "export FOO=bar && exec $SHELL"))))

(ert-deftest devops--ghostty-command-remote-test ()
  "Remote TRAMP dir becomes an ssh -t invocation with cd."
  (should (equal (devops--ghostty-command "/ssh:deploy@example.com:/srv/app")
                 '("ghostty" "-e" "ssh" "-t" "deploy@example.com"
                   "cd /srv/app && $SHELL"))))

(ert-deftest devops--ghostty-command-remote-env-test ()
  "Remote dir with env vars exports them in the remote command."
  (should (equal (devops--ghostty-command "/ssh:deploy@example.com:/srv/app"
                                          '(("FOO" . "bar")))
                 '("ghostty" "-e" "ssh" "-t" "deploy@example.com"
                   "cd /srv/app && export FOO=bar && $SHELL"))))

(ert-deftest devops--ghostty-command-remote-no-user-test ()
  "Remote dir without a user part targets the bare host."
  (should (equal (devops--ghostty-command "/ssh:example.com:/srv/app")
                 '("ghostty" "-e" "ssh" "-t" "example.com"
                   "cd /srv/app && $SHELL"))))

(ert-deftest devops--ghostel-buffer-name-test ()
  "Each target gets its own ghostel terminal, local or remote."
  (should (equal (devops--ghostel-buffer-name "/ssh:deploy@example.com:/srv/app/")
                 "*ghostel /ssh:deploy@example.com:/srv/app/*"))
  (should-not (equal (devops--ghostel-buffer-name "/ssh:web1:/srv/")
                     (devops--ghostel-buffer-name "/ssh:web2:/srv/"))))

(ert-deftest devops--ghostel-environment-test ()
  "Env vars become KEY=VALUE entries, any value printed as text."
  (should (equal (devops--ghostel-environment '(("FOO" . "a b") ("N" . 3)))
                 '("FOO=a b" "N=3")))
  (should-not (devops--ghostel-environment nil)))

(ert-deftest devops--terminal-input-test ()
  "Exports, shell-quoted, come before the body; nothing to paste is nil."
  (should (equal (devops--terminal-input '(("FOO" . "a b")) "echo $FOO")
                 "export FOO=a\\ b\necho $FOO"))
  (should (equal (devops--terminal-input nil "ls") "ls"))
  (should (equal (devops--terminal-input '(("N" . 3)) nil) "export N=3"))
  (should-not (devops--terminal-input nil nil)))

(defvar ghostel-buffer-name)
(defvar ghostel-environment)

(defmacro devops-test--with-fake-ghostel (&rest body)
  "Run BODY with a stand-in for the ghostel package.
`ghostel' records the buffer name and environment it was called with in
`started' and returns a buffer of that name; `ghostel-paste-string'
records its text in `pasted' and `ghostel-send-key' its key in `keys'.
A terminal is running a command while `busy' is non-nil.  Buffers it
made are killed afterwards."
  (declare (indent 0) (debug t))
  ;; `features' is not special, so it is set and restored, not let-bound.
  `(let ((saved-features features)
         (ghostel-buffer-name "*ghostel*")
         (ghostel-environment '("KEEP=1"))
         (started nil)
         (pasted nil)
         (keys nil)
         (busy nil))
     (cl-letf (((symbol-function 'ghostel)
                (lambda (&optional _arg)
                  (push (list ghostel-buffer-name ghostel-environment) started)
                  (get-buffer-create ghostel-buffer-name)))
               ((symbol-function 'ghostel-paste-string)
                (lambda (text) (push (list (buffer-name) text) pasted)))
               ((symbol-function 'ghostel-send-key)
                (lambda (key &optional _mods) (push key keys)))
               ((symbol-function 'ghostel-alt-screen-p) #'ignore)
               ((symbol-function 'ghostel-command-running-p)
                (lambda () busy)))
       (unwind-protect
           (progn
             (push 'ghostel features)
             ,@body)
         (setq features saved-features)
         (dolist (s started)
           (when-let* ((buf (get-buffer (car s))))
             (kill-buffer buf)))))))

(ert-deftest devops--open-ghostel-new-terminal-test ()
  "A new terminal gets the env vars in its environment; nothing is pasted."
  (devops-test--with-local-target dir
    (devops-test--with-fake-ghostel
      (devops--open-ghostel dir '(("FOO" . "bar")) "echo $FOO")
      (should (equal started
                     `((,(devops--ghostel-buffer-name (file-name-as-directory dir))
                        ("FOO=bar" "KEEP=1")))))
      (should-not pasted))))

(ert-deftest devops--open-ghostel-open-terminal-test ()
  "A terminal already open gets exports and body pasted, not its environment."
  (devops-test--with-local-target dir
    (devops-test--with-fake-ghostel
      (let ((name (devops--ghostel-buffer-name (file-name-as-directory dir))))
        (get-buffer-create name)
        (push (list name nil) started)  ; so the macro kills it
        (devops--open-ghostel dir '(("FOO" . "bar")) "echo $FOO")
        (should (equal (car started) `(,name ("KEEP=1"))))
        (should (equal pasted `((,name "export FOO=bar\necho $FOO"))))))))

(ert-deftest devops--run-in-ghostel-new-terminal-test ()
  "A new terminal gets the env vars in its environment and runs the body."
  (devops-test--with-local-target dir
    (devops-test--with-fake-ghostel
      (devops--run-in-ghostel dir '(("FOO" . "bar")) "echo $FOO")
      (let ((name (devops--ghostel-buffer-name dir)))
        (should (equal started `((,name ("FOO=bar" "KEEP=1")))))
        (should (equal pasted `((,name "echo $FOO"))))
        (should (equal keys '("return")))))))

(ert-deftest devops--run-in-ghostel-open-terminal-test ()
  "A terminal at a prompt gets the exports and body, then return."
  (devops-test--with-local-target dir
    (devops-test--with-fake-ghostel
      (let ((name (devops--ghostel-buffer-name dir)))
        (get-buffer-create name)
        (push (list name nil) started)
        (devops--run-in-ghostel dir '(("FOO" . "bar")) "echo $FOO")
        (should (equal pasted `((,name "export FOO=bar\necho $FOO"))))
        (should (equal keys '("return")))))))

(ert-deftest devops--run-in-ghostel-busy-test ()
  "Nothing is typed into a terminal while a command runs in it."
  (devops-test--with-local-target dir
    (devops-test--with-fake-ghostel
      (get-buffer-create (devops--ghostel-buffer-name dir))
      (push (list (devops--ghostel-buffer-name dir) nil) started)
      (setq busy t)
      (should-error (devops--run-in-ghostel dir nil "echo hi")
                    :type 'user-error)
      (should-not pasted)
      (should-not keys))))

(ert-deftest devops--block-terminal-dir-test ()
  "A block's own :dir wins, then the target unless opted out, then here."
  (devops-test--with-org
      "#+TARGET: web /ssh:web1:/srv/\n\n* H\t:web:\n"
    (should (equal (devops--block-terminal-dir '((:dir . "/opt/")))
                   "/opt/"))
    (should (equal (devops--block-terminal-dir nil) "/ssh:web1:/srv/"))
    (should (equal (devops--block-terminal-dir '((:target . "nil")))
                   default-directory))))

(ert-deftest devops-run-in-terminal-not-shell-test ()
  "Only a shell block with a body can be run in the terminal."
  (devops-test--with-org
      "* H\n\n#+begin_src emacs-lisp\n  (+ 1 2)\n#+end_src\n"
    (goto-char (point-min))
    (re-search-forward "begin_src")
    (should-error (devops-run-in-terminal) :type 'user-error)))

(defmacro devops-test--with-terminal-run (dir &rest body)
  "Run BODY in a sh block's org buffer, its target DIR, with a fake ghostel.
`events' collects what `devops-terminal-run-functions' are told, newest
first, as (EVENT . RUN)."
  (declare (indent 1))
  `(devops-test--with-fake-ghostel
     (let* ((events nil)
            (devops-terminal-run-functions
             (list (lambda (event run) (push (cons event run) events)))))
       (unwind-protect
           (devops-test--with-org
               (format (concat "#+TARGET: %s (local)\n\n"
                               "* Run\t\t:local:\n\n"
                               "#+begin_src sh\necho hi\n#+end_src\n")
                       ,dir)
             (goto-char (point-min))
             (re-search-forward "begin_src")
             ,@body)
         (devops--terminal-run-unwatch)))))

(ert-deftest devops-terminal-run-functions-test ()
  "A run in the terminal is told at its start, and at its end with what
the terminal showed and the exit status the shell gave."
  (devops-test--with-local-target dir
    (devops-test--with-terminal-run dir
      (let ((terminal (get-buffer-create (devops--ghostel-buffer-name dir))))
        (push (list (buffer-name terminal) nil) started)
        (with-current-buffer terminal (insert "earlier\n$"))
        (devops-run-in-terminal)
        (pcase-let ((`((start . ,run)) events))
          (should (equal (plist-get run :body) "echo hi"))
          (should (equal (plist-get run :dir) dir))
          (should (= (plist-get run :pos)
                     (save-excursion (org-babel-where-is-src-block-head)))))
        (should (equal pasted `((,(buffer-name terminal) "echo hi"))))
        ;; the prompt drawn again is no end, and neither is a check
        ;; while the command runs
        (devops--terminal-run-finished terminal 0)
        (devops--terminal-run-check)
        (devops--terminal-run-started terminal)
        (setq busy t)
        (devops--terminal-run-check)
        (should (= (length events) 1))
        (with-current-buffer terminal (insert " echo hi\nhi\n$ "))
        (setq busy nil)
        (devops--terminal-run-finished terminal 3)
        (devops--terminal-run-check)
        (pcase-let ((`((end . ,end) (start . ,start)) events))
          (should (eq (plist-get end :id) (plist-get start :id)))
          (should (eq (plist-get end :terminal) terminal))
          (should (equal (plist-get end :exit) 3))
          (should (equal (plist-get end :output) "echo hi\nhi"))
          (should-not (plist-get end :error)))
        (should-not devops--terminal-runs)
        (should-not devops--terminal-run-timer)))))

(ert-deftest devops-terminal-run-refused-test ()
  "A function that signals at the start stops the run."
  (devops-test--with-local-target dir
    (devops-test--with-terminal-run dir
      (let ((devops-terminal-run-functions
             (list (lambda (_event _run) (user-error "No")))))
        (should-error (devops-run-in-terminal) :type 'user-error))
      (should-not started)
      (should-not pasted)
      (should-not devops--terminal-runs))))

(ert-deftest devops-terminal-run-busy-test ()
  "A run a busy terminal refuses is told its end, with the error."
  (devops-test--with-local-target dir
    (devops-test--with-terminal-run dir
      (get-buffer-create (devops--ghostel-buffer-name dir))
      (push (list (devops--ghostel-buffer-name dir) nil) started)
      (setq busy t)
      (should-error (devops-run-in-terminal) :type 'user-error)
      (pcase-let ((`((end . ,end) (start . ,_)) events))
        (should (string-match-p "busy" (plist-get end :error))))
      (should-not devops--terminal-runs))))

(ert-deftest devops-terminal-run-closed-test ()
  "A run whose terminal is killed ends with an error."
  (devops-test--with-local-target dir
    (devops-test--with-terminal-run dir
      (devops-run-in-terminal)
      (kill-buffer (devops--ghostel-buffer-name dir))
      (devops--terminal-run-check)
      (pcase-let ((`((end . ,end) (start . ,_)) events))
        (should (string-match-p "closed" (plist-get end :error)))))))

(ert-deftest devops-terminal-run-no-marks-test ()
  "Without the shell's marks, a local run ends when nothing runs any more.
A remote one cannot tell, and goes on."
  (devops-test--with-local-target dir
    (devops-test--with-terminal-run dir
      (devops-run-in-terminal)
      (setq busy t)
      (devops--terminal-run-check)
      (should (= (length events) 1))
      (setq busy nil)
      (let ((entry (car devops--terminal-runs)))
        (devops--terminal-run-put entry :dir "/ssh:web1:/srv/")
        (devops--terminal-run-check)
        (should (= (length events) 1))
        (devops--terminal-run-put entry :dir dir))
      (devops--terminal-run-check)
      (should (eq (car (car events)) 'end))
      (should-not (plist-get (cdr (car events)) :exit)))))

(ert-deftest devops-terminal-run-untold-test ()
  "With no function to tell, a run is not followed."
  (devops-test--with-local-target dir
    (devops-test--with-terminal-run dir
      (let ((devops-terminal-run-functions nil))
        (devops-run-in-terminal))
      (should pasted)
      (should-not devops--terminal-runs)
      (should-not devops--terminal-run-timer))))

(ert-deftest devops--terminal-output-test ()
  "The output is what came after the text before, less the same prompt."
  (should (equal (devops--terminal-output "old\n~ % " "old\n~ % ls\na b\n~ %")
                 "ls\na b"))
  (should (equal (devops--terminal-output "" "~ % ls\na\n/tmp % ")
                 "~ % ls\na\n/tmp %"))
  ;; scrolled off: the text before is no prefix any more
  (should (equal (devops--terminal-output "gone\n$" "$ ls\na\n$") "$ ls\na")))

;;; Drift detection (devops-drift.el)

(defmacro devops-test--with-drift-check (target org-fmt &rest body)
  "Run a whole-buffer drift check against a fresh local TARGET.
ORG-FMT is a format string receiving TARGET.  BODY runs with `entries'
bound to the drift entries and `root' to the temp tangle root (removed
afterwards), in an org buffer visiting the formatted text."
  (declare (indent 2))
  `(devops-test--with-local-target ,target
     (devops-test--with-org (format ,org-fmt ,target)
       (let* ((result (devops-drift--check (current-buffer) t))
              (root (car result))
              (entries (cdr result)))
         (unwind-protect
             (progn ,@body)
           (delete-directory root t))))))

(ert-deftest devops-drift--localize-path-test ()
  "Map :tangle paths to collision-free relative temp paths."
  (should (equal (devops-drift--localize-path "~/foo.txt") "home/foo.txt"))
  (should (equal (devops-drift--localize-path "~admin/foo.txt")
                 "home/admin/foo.txt"))
  (should (equal (devops-drift--localize-path "/etc/app.conf") "etc/app.conf"))
  (should (equal (devops-drift--localize-path "conf/app.conf") "conf/app.conf"))
  ;; TRAMP paths reduce to their remote-local part first.
  (should (equal (devops-drift--localize-path "/ssh:host:~/x.txt")
                 "home/x.txt"))
  (should (equal (devops-drift--localize-path "/ssh:host:/etc/x.conf")
                 "etc/x.conf")))

(ert-deftest devops-drift--destination-test ()
  "Map a :tangle path to (LOCAL . REMOTE)."
  (should (equal (devops-drift--destination "/ssh:host1:" "/tmp/root" "~/foo.txt" nil)
                 '("/tmp/root/home/foo.txt" . "/ssh:host1:~/foo.txt")))
  ;; An already-TRAMP path keeps itself as remote but tangles locally.
  (should (equal (devops-drift--destination
                  "/ssh:host1:" "/tmp/root" "/ssh:other:/etc/x.conf" nil)
                 '("/tmp/root/etc/x.conf" . "/ssh:other:/etc/x.conf"))))

(ert-deftest devops-drift--destination-skipped-test ()
  "Blocks with nothing to compare are left out, and so not tangled at all."
  (should-not (devops-drift--destination "/ssh:host1:" "/tmp/root" "yes" nil))
  (should-not (devops-drift--destination
               "/ssh:host1:" "/tmp/root" "~/bar.txt" '((:target . "nil")))))

(ert-deftest devops-drift-check-target-nil-skipped-test ()
  "A block that opted out of the target is not drift-checked."
  (devops-test--with-local-target target
    (devops-test--with-local-target here
      (devops-test--with-org
          (format (concat "#+TARGET: %s (local)\n\n"
                          "* Deploy\t\t:local:\n\n"
                          "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n\n"
                          "#+begin_src txt :target nil :tangle local.txt\n"
                          "stays here\n#+end_src\n")
                  target)
        (let ((default-directory here))
          (devops-tangle-headline (current-buffer) "Deploy"))
        (let* ((result (devops-drift--check (current-buffer) t))
               (entries (cdr result)))
          (unwind-protect
              (progn
                (should (= 1 (length entries)))
                (should (equal (plist-get (car entries) :path) "foo.txt")))
            (delete-directory (car result) t)))))))

(ert-deftest devops-drift-check-in-sync-test ()
  "A target that matches its tangled output reports `same'."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
                target)
      (devops-tangle-headline (current-buffer) "Deploy")
      (let* ((result (devops-drift--check (current-buffer) t))
             (entries (cdr result)))
        (unwind-protect
            (progn
              (should (= 1 (length entries)))
              (let ((entry (car entries)))
                (should (eq (plist-get entry :status) :same))
                (should (equal (plist-get entry :remote)
                               (concat target "foo.txt")))
                (should (equal (plist-get entry :path) "foo.txt"))))
          (delete-directory (car result) t))))))

(ert-deftest devops-drift-check-comments-link-test ()
  "A freshly tangled block with `:comments link' is in sync, link and all."
  (devops-test--with-local-target target
    (devops-test--with-local-target here
      (let ((org (expand-file-name "notes.org" here))
            (org-babel-tangle-use-relative-file-links t)
            buf)
        (with-temp-file org
          (insert (format (concat "#+TARGET: %s (local)\n\n"
                                  "* Deploy\t\t:local:\n\n"
                                  "#+begin_src sh :tangle out.sh :comments link\n"
                                  "echo hi\n#+end_src\n")
                          target)))
        (unwind-protect
            (progn
              (setq buf (find-file-noselect org))
              (devops-tangle-all buf)
              (let* ((result (devops-drift--check buf t))
                     (entries (cdr result)))
                (unwind-protect
                    (should (equal (mapcar (lambda (e) (plist-get e :status))
                                           entries)
                                   '(:same)))
                  (delete-directory (car result) t))))
          (when buf (kill-buffer buf)))))))

(ert-deftest devops-drift-check-drift-test ()
  "A target file that was changed out-of-band reports `drift'."
  (devops-test--with-drift-check target
      (concat "#+TARGET: %s (local)\n\n"
              "* Deploy\t\t:local:\n\n"
              "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
    (ignore entries root)
    (with-temp-file (concat target "foo.txt") (insert "changed on server\n"))
    ;; Re-run: previous check tangled but target now differs.
    (let ((again (devops-drift--check (current-buffer) t)))
      (unwind-protect
          (should (eq (plist-get (car (cdr again)) :status) :drift))
        (delete-directory (car again) t)))))

(ert-deftest devops-drift-check-missing-test ()
  "A target file that does not exist reports `missing'."
  (devops-test--with-drift-check target
      (concat "#+TARGET: %s (local)\n\n"
              "* Deploy\t\t:local:\n\n"
              "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
    (ignore root)
    (should (= 1 (length entries)))
    (should (eq (plist-get (car entries) :status) :missing))))

(ert-deftest devops-drift-check-current-heading-test ()
  "Without ALL, only the heading at point is checked."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* One\t\t:local:\n\n"
                        "#+begin_src txt :tangle a.txt\nAAA\n#+end_src\n\n"
                        "* Two\t\t:local:\n\n"
                        "#+begin_src txt :tangle b.txt\nBBB\n#+end_src\n")
                target)
      (goto-char (point-min))
      (re-search-forward "^\\* One")
      (let ((result (devops-drift--check (current-buffer))))
        (unwind-protect
            (progn
              (should (= 1 (length (cdr result))))
              (should (equal (plist-get (car (cdr result)) :path) "a.txt")))
          (delete-directory (car result) t))))))

;;; Drift detection, noninteractive (devops-drift.el)

(defvar devops-test--drift-org
  (concat "#+TARGET: %s (local)\n\n"
          "* One\t\t:local:\n"
          ":PROPERTIES:\n:CUSTOM_ID: one\n:END:\n\n"
          "#+begin_src txt :tangle a.txt\nAAA\n#+end_src\n\n"
          "* Two\t\t:local:\n\n"
          "#+begin_src txt :tangle b.txt\nBBB\n#+end_src\n")
  "Two target-tagged headings, one file each.  Takes a target directory.")

(ert-deftest devops-drift-all-data-test ()
  "Entries are alists keyed by keywords, one per tangled file."
  (devops-test--with-local-target target
    (devops-test--with-org (format devops-test--drift-org target)
      (devops-tangle-all (current-buffer))
      (let ((entries (devops-drift-all (current-buffer))))
        (should (= 2 (length entries)))
        ;; An alist, not a plist: this is what cljbang reads as a map.
        (should (consp (car (car entries))))
        (let ((entry (car entries)))
          (should (eq (alist-get :status entry) :same))
          (should (equal (alist-get :tag entry) "local"))
          (should (equal (alist-get :path entry) "a.txt"))
          (should (equal (alist-get :remote entry) (concat target "a.txt")))
          (should (equal (alist-get :target entry) target))
          (should-not (alist-get :diff entry)))))))

(ert-deftest devops-drift-all-leaves-no-temp-tree-test ()
  "The noninteractive check owns its temp tangle tree and removes it."
  (devops-test--with-local-target target
    (devops-test--with-org (format devops-test--drift-org target)
      (let ((before (directory-files temporary-file-directory nil "\\`devops-drift-")))
        (devops-drift-all (current-buffer))
        (should (equal before
                       (directory-files temporary-file-directory
                                        nil "\\`devops-drift-")))))))

(ert-deftest devops-drift-headline-test ()
  "A headline selector checks that subtree only."
  (devops-test--with-local-target target
    (devops-test--with-org (format devops-test--drift-org target)
      (let ((entries (devops-drift-headline (current-buffer) "Two\n")))
        (should (= 1 (length entries)))
        (should (equal (alist-get :path (car entries)) "b.txt"))
        (should (eq (alist-get :status (car entries)) :missing))))))

(ert-deftest devops-drift-custom-id-test ()
  "A CUSTOM_ID selector checks that subtree only."
  (devops-test--with-local-target target
    (devops-test--with-org (format devops-test--drift-org target)
      (let ((entries (devops-drift-custom-id (current-buffer) " one ")))
        (should (= 1 (length entries)))
        (should (equal (alist-get :path (car entries)) "a.txt"))))))

(ert-deftest devops-drift-selector-not-found-test ()
  "An unknown selector is an error, not an empty result."
  (devops-test--with-local-target target
    (devops-test--with-org (format devops-test--drift-org target)
      (should-error (devops-drift-headline (current-buffer) "Three"))
      (should-error (devops-drift-custom-id (current-buffer) "three")))))

(ert-deftest devops-drift-at-test ()
  "Drift-check the heading at a position, which may be inside it."
  (devops-test--with-local-target target
    (devops-test--with-org (format devops-test--drift-org target)
      (let ((pos (save-excursion
                   (goto-char (point-min))
                   (search-forward "AAA")
                   (point)))
            (here (point)))
        (let ((entries (devops-drift-at (current-buffer) pos)))
          (should (= (point) here))
          (should (= 1 (length entries)))
          (should (equal (alist-get :path (car entries)) "a.txt"))
          (should (eq (alist-get :status (car entries)) :missing)))))))

;;; Tangle plan

(ert-deftest devops-command-functions-noninteractive-drift-test ()
  "The noninteractive drift checks run `devops-command-functions' too."
  (devops-test--with-local-target target
    (devops-test--with-org (format devops-test--drift-org target)
      (let ((buf (current-buffer)))
        (devops-test--with-command-headings calls
          (let ((at (devops-drift-at buf (point-max)))
                (headline (devops-drift-headline buf "One"))
                (custom-id (devops-drift-custom-id buf "one"))
                (all (devops-drift-all buf)))
            (should (equal calls
                           `(("drift" nil "Two" ,at nil)
                             ("drift" nil "One" ,headline nil)
                             ("drift" nil "One" ,custom-id nil)
                             ("drift" t "Two" ,all nil))))))))))

(ert-deftest devops-drift-file-source-test ()
  "SOURCE may be a file name; a non-org file is refused."
  (devops-test--with-local-target target
    (let ((org (make-temp-file "devops-drift-src-" nil ".org"))
          (txt (make-temp-file "devops-drift-src-" nil ".txt")))
      (unwind-protect
          (progn
            (with-temp-file org (insert (format devops-test--drift-org target)))
            (let ((entries (devops-drift-all org)))
              (should (= 2 (length entries)))
              (should (eq (alist-get :status (car entries)) :missing)))
            (should-error (devops-drift-all txt)))
        (dolist (file (list org txt))
          (let ((buf (get-file-buffer file)))
            (when buf (kill-buffer buf)))
          (delete-file file))))))

(ert-deftest devops-drift-diff-test ()
  "A drifting file carries a unified diff labelled by remote and :tangle path."
  (devops-test--with-local-target target
    (devops-test--with-org (format devops-test--drift-org target)
      (devops-tangle-all (current-buffer))
      (with-temp-file (concat target "a.txt") (insert "changed on server\n"))
      (let* ((entries (devops-drift-all (current-buffer)))
             (entry (car entries))
             (diff (alist-get :diff entry)))
        (should (eq (alist-get :status entry) :drift))
        (should (string-match-p (concat "^--- " (regexp-quote (concat target "a.txt")))
                                diff))
        (should (string-match-p "^\\+\\+\\+ a\\.txt (local)" diff))
        (should (string-match-p "^-changed on server$" diff))
        (should (string-match-p "^\\+AAA$" diff))))))

(ert-deftest devops-drift-ok-p-test ()
  "Everything in sync is ok; a single drift, or no entries at all, is not."
  (should (devops-drift-ok-p '(((:status . :same)) ((:status . :same)))))
  (should-not (devops-drift-ok-p '(((:status . :same)) ((:status . :drift)))))
  (should-not (devops-drift-ok-p nil)))

(ert-deftest devops-drift-summary-test ()
  "The summary lists a line per entry, then the diffs."
  (let ((text (devops-drift-summary
               '(((:status . :same) (:tag . "s1") (:path . "a.txt")
                  (:remote . "/ssh:h:a.txt") (:detail) (:diff))
                 ((:status . :drift) (:tag . "s1") (:path . "b.txt")
                  (:remote . "/ssh:h:b.txt") (:detail) (:diff . "@@ diff @@"))
                 ((:status . :error) (:tag . "s2") (:path . "c.txt")
                  (:remote . "/ssh:h2:c.txt") (:detail . "no route")
                  (:diff))))))
    (should (string-match-p "^ok +s1 +/ssh:h:a\\.txt$" text))
    (should (string-match-p "^DRIFT +s1 +/ssh:h:b\\.txt$" text))
    (should (string-match-p "^ERROR +s2 +/ssh:h2:c\\.txt (no route)$" text))
    (should (string-suffix-p "\n\n@@ diff @@" text))))

(ert-deftest devops-drift-table-test ()
  "The table has a header, an hline, and a row per entry."
  (let ((table (devops-drift-table
                '(((:status . :missing) (:tag . "s1") (:path . "a.txt")
                   (:remote . "/ssh:h:a.txt") (:detail) (:diff))))))
    (should (equal (nth 0 table) '("Status" "Tag" "Path" "Remote")))
    (should (eq (nth 1 table) 'hline))
    (should (equal (nth 2 table)
                   '("MISSING" "s1" "a.txt" "/ssh:h:a.txt")))))

(ert-deftest devops-drift-report-test ()
  "The report buffer renders statuses; RET jumps to the source block."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
                target)
      (let ((source (current-buffer)))
        (org-back-to-heading)
        (devops-drift)
        (let ((report (get-buffer "*Drift Report*")))
          (unwind-protect
              (with-current-buffer report
                (should (derived-mode-p 'devops-drift-report-mode))
                (goto-char (point-min))
                (should (search-forward "MISSING" nil t))
                (should (search-forward (concat target "foo.txt") nil t))
                ;; Temp tangle output exists while the report lives.
                (should (file-exists-p
                         (expand-file-name "local/foo.txt" devops-drift--root)))
                (goto-char (point-min))
                (devops-drift-report-visit)
                (should (eq (current-buffer) source))
                (should (looking-at "#\\+begin_src txt :tangle foo.txt")))
            (when (buffer-live-p report) (kill-buffer report))))))))

(ert-deftest devops-drift-report-cleanup-test ()
  "Killing the report buffer removes its temp tangle directory."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
                target)
      (org-back-to-heading)
      (devops-drift)
      (let* ((report (get-buffer "*Drift Report*"))
             (root (buffer-local-value 'devops-drift--root report)))
        (should (file-directory-p root))
        (kill-buffer report)
        (should-not (file-directory-p root))))))

(defun devops-test--indicator-overlays (pos)
  "Return drift indicator overlays on the line containing POS."
  (save-excursion
    (goto-char pos)
    (seq-filter (lambda (ov) (overlay-get ov 'devops-drift))
                ;; Bound past eol: `overlays-in' drops empty overlays
                ;; sitting exactly at its END position.
                (overlays-in (line-beginning-position)
                             (min (1+ (line-end-position)) (point-max))))))

(ert-deftest devops-drift-indicator-dots-test ()
  "A checked block gets one dot per target, in tag order, with status faces."
  (devops-test--with-local-target t1
    (devops-test--with-local-target t2
      (devops-test--with-org
          (format (concat "#+TARGET: %s (host1)\n"
                          "#+TARGET: %s (host2)\n\n"
                          "* Deploy\t\t:host1:host2:\n\n"
                          "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
                  t1 t2)
        (devops-tangle-headline (current-buffer) "Deploy")
        ;; host1 stays in sync; host2's copy disappears out-of-band.
        (delete-file (concat t2 "foo.txt"))
        (let ((result (devops-drift--check (current-buffer) t)))
          (unwind-protect
              (progn
                (devops-drift--decorate-source (current-buffer) (cdr result))
                (goto-char (point-min))
                (search-forward "#+begin_src txt")
                (let ((ovs (devops-test--indicator-overlays (point))))
                  (should (= 1 (length ovs)))
                  (let ((dots (overlay-get (car ovs) 'after-string)))
                    (should (equal (substring-no-properties dots) "  ●●"))
                    (should (eq (get-text-property 2 'face dots) 'success))
                    (should (eq (get-text-property 3 'face dots) 'error))
                    (should (string-prefix-p
                             "host1: ok" (get-text-property 2 'help-echo dots)))
                    (should (string-prefix-p
                             "host2: MISSING"
                             (get-text-property 3 'help-echo dots)))))
                (devops-drift-clear-indicators)
                (should-not (devops-test--indicator-overlays (point))))
            (delete-directory (car result) t)))))))

(ert-deftest devops-drift-indicator-via-command-test ()
  "`devops-drift' decorates the source; a re-run replaces the overlays."
  (devops-test--with-local-target target
    (devops-test--with-org
        (format (concat "#+TARGET: %s (local)\n\n"
                        "* Deploy\t\t:local:\n\n"
                        "#+begin_src txt :tangle foo.txt\nhello\n#+end_src\n")
                target)
      (let ((source (current-buffer)))
        (org-back-to-heading)
        (devops-drift)
        (let ((report (get-buffer "*Drift Report*")))
          (unwind-protect
              (progn
                (with-current-buffer source
                  (goto-char (point-min))
                  (search-forward "#+begin_src txt")
                  (should (= 1 (length
                                (devops-test--indicator-overlays (point)))))
                  ;; Second run must not stack a second overlay.
                  (org-back-to-heading)
                  (devops-drift))
                (with-current-buffer source
                  (goto-char (point-min))
                  (search-forward "#+begin_src txt")
                  (should (= 1 (length
                                (devops-test--indicator-overlays (point)))))))
            (when (buffer-live-p report) (kill-buffer report))))))))

;;; devops-lob (README: per-project tools.org)

(defvar devops-test--tools-org
  (concat "#+title: Tools\n\n"
          "#+name: deploy\n"
          "#+begin_src sh :var env=\"staging\"\n"
          "./deploy.sh $env\n#+end_src\n\n"
          "#+name: health-check\n"
          "#+begin_src sh :var host=\"localhost\"\n"
          "curl -sf http://$host/health\n#+end_src\n")
  "The README's tools.org example.")

(defmacro devops-test--with-project (root-var tools-content &rest body)
  "Run BODY with ROOT-VAR bound to a fresh project root (contains .git).
When TOOLS-CONTENT is non-nil, write it to tools.org at the root.
`default-directory' is the root; LOB globals and the devops registry are
isolated so tests never touch real state.  Everything is removed after."
  (declare (indent 2))
  `(let ((,root-var (file-name-as-directory (make-temp-file "devops-proj-" t)))
         (org-babel-library-of-babel nil)
         (devops--lob-project-registry nil)
         (project-list-file (make-temp-file "devops-projects-")))
     (unwind-protect
         (progn
           (make-directory (expand-file-name ".git" ,root-var))
           (when ,tools-content
             (with-temp-file (expand-file-name "tools.org" ,root-var)
               (insert ,tools-content)))
           (let ((default-directory ,root-var))
             ,@body))
       (delete-file project-list-file)
       (delete-directory ,root-var t))))

(ert-deftest devops--lob-names-in-file-test ()
  "Collect named src block symbols from a file."
  (devops-test--with-project root devops-test--tools-org
    (should (equal (devops--lob-names-in-file
                    (expand-file-name "tools.org" root))
                   '(deploy health-check)))))

(ert-deftest devops-lob-load-project-tools-test ()
  "Load tools.org into the LOB; loading twice doesn't duplicate."
  (devops-test--with-project root devops-test--tools-org
    (devops-lob-load-project-tools)
    (should (assq 'deploy org-babel-library-of-babel))
    (should (assq 'health-check org-babel-library-of-babel))
    (should (= 1 (length devops--lob-project-registry)))
    (devops-lob-load-project-tools)
    (should (= 1 (length devops--lob-project-registry)))))

(ert-deftest devops-lob-load-no-tools-file-test ()
  "A project without tools.org loads nothing."
  (devops-test--with-project root nil
    (devops-lob-load-project-tools)
    (should (null org-babel-library-of-babel))
    (should (null devops--lob-project-registry))))

(ert-deftest devops-lob-unload-project-tools-test ()
  "Unloading removes the project's LOB entries and registry row."
  (devops-test--with-project root devops-test--tools-org
    (devops-lob-load-project-tools)
    (devops-lob-unload-project-tools)
    (should (null org-babel-library-of-babel))
    (should (null devops--lob-project-registry))))

(ert-deftest devops-lob-reload-project-tools-test ()
  "Reload picks up edits to tools.org and drops removed entries."
  (devops-test--with-project root devops-test--tools-org
    (devops-lob-load-project-tools)
    (with-temp-file (expand-file-name "tools.org" root)
      (insert "#+name: rollback\n#+begin_src sh\n./rollback.sh\n#+end_src\n"))
    (devops-lob-reload-project-tools)
    (should (assq 'rollback org-babel-library-of-babel))
    (should-not (assq 'deploy org-babel-library-of-babel))))

(ert-deftest devops-lob-unload-all-test ()
  "Unload-all clears every tracked entry."
  (devops-test--with-project root devops-test--tools-org
    (devops-lob-load-project-tools)
    (devops-lob-unload-all)
    (should (null org-babel-library-of-babel))
    (should (null devops--lob-project-registry))))

(ert-deftest devops-lob-tool-blocks-test ()
  "Summarize and filter loaded LOB entries (README inspect example)."
  (devops-test--with-project root devops-test--tools-org
    (devops-lob-load-project-tools)
    (should (= 2 (length (devops-lob-tool-blocks))))
    (let ((filtered (devops-lob-tool-blocks "deploy")))
      (should (= 1 (length filtered)))
      (let ((entry (car filtered)))
        (should (eq (nth 0 entry) 'deploy))
        (should (equal (nth 1 entry) "sh"))
        (should (eq (caar (nth 2 entry)) :var))))))

;;; devops-lob :TOOLS: property

(defmacro devops-test--with-tools-files (spec &rest body)
  "Bind each (VAR . CONTENT) in SPEC to a temp tools file, run BODY."
  (declare (indent 1))
  `(let ((devops--lob-file-cache (make-hash-table :test #'equal))
         (org-babel-library-of-babel nil)
         ,@(mapcar (lambda (x) `(,(car x) (make-temp-file "devops-tools-" nil ".org")))
                   spec))
     (unwind-protect
         (progn
           ,@(mapcar (lambda (x) `(with-temp-file ,(car x) (insert ,(cdr x)))) spec)
           ,@body)
       ,@(mapcar (lambda (x) `(delete-file ,(car x))) spec))))

(defun devops-test--tool (name body)
  (format "#+name: %s\n#+begin_src sh\n%s\n#+end_src\n" name body))

(defun devops-test--info-body (name)
  "Body of tool NAME as `org-babel-lob--src-info' finds it at point."
  (nth 1 (org-babel-lob--src-info name)))

(ert-deftest devops-lob-tools-property-order-test ()
  "TOOLS+ accumulates, the last file wins, children inherit, siblings don't."
  (devops-test--with-tools-files
      ((a . (concat (devops-test--tool "t" "from-a") (devops-test--tool "only-a" "x")))
       (b . (devops-test--tool "t" "from-b")))
    (with-temp-buffer
      (org-mode)
      (insert (format "* P\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n:TOOLS+: [[file:%s]]\n:END:\n** Child\n* Sibling\n" a b))
      (devops-lob-mode 1)
      (unwind-protect
          (progn
            (goto-char (point-min)) (re-search-forward "^\\*\\* Child")
            (should (equal (devops--lob-tool-files) (list a b)))
            (should (equal (devops-test--info-body "t") "from-b"))
            (should (devops-test--info-body "only-a"))
            (re-search-forward "^\\* Sibling")
            (should-not (devops--lob-tool-files))
            (should-not (devops-test--info-body "t"))
            (should-not org-babel-library-of-babel))
        (devops-lob-mode -1)))))

(ert-deftest devops-lob-tools-precedence-test ()
  "Buffer blocks beat heading tools, which beat the global LOB."
  (devops-test--with-tools-files ((a . (concat (devops-test--tool "t" "tool")
                                               (devops-test--tool "g" "tool-g"))))
    (setq org-babel-library-of-babel
          (list (cons 'g (list "sh" "global" nil "" nil nil nil nil))
                (cons 'h (list "sh" "global-h" nil "" nil nil nil nil))))
    (with-temp-buffer
      (org-mode)
      (insert (format "* P\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n:END:\n#+name: t\n#+begin_src sh\nbuffer\n#+end_src\n" a))
      (devops-lob-mode 1)
      (unwind-protect
          (progn
            (goto-char (point-max))
            (should (equal (devops-test--info-body "t") "buffer"))
            (should (equal (devops-test--info-body "g") "tool-g"))
            (should (equal (devops-test--info-body "h") "global-h")))
        (devops-lob-mode -1)))))

(ert-deftest devops-lob-tools-cache-test ()
  "A tools file is read once until its mtime or size changes."
  (devops-test--with-tools-files ((a . (devops-test--tool "t" "one")))
    (let ((reads 0)
          (time (time-add (current-time) 5)))
      (cl-letf (((symbol-function 'devops--lob-read-file)
                 (let ((orig (symbol-function 'devops--lob-read-file)))
                   (lambda (f) (cl-incf reads) (funcall orig f)))))
        (devops--lob-file-entries a)
        (devops--lob-file-entries a)
        (should (= reads 1))
        (with-temp-file a (insert (devops-test--tool "t" "two")))
        (set-file-times a time)
        (should (equal (nth 1 (cdr (assq 't (devops--lob-file-entries a)))) "two"))
        (should (= reads 2))
        ;; Same mtime, another size.
        (with-temp-file a (insert (devops-test--tool "t" "three")))
        (set-file-times a time)
        (should (equal (nth 1 (cdr (assq 't (devops--lob-file-entries a)))) "three"))
        (should (= reads 3))))))

(defmacro devops-test--with-tools-buffer (text &rest body)
  "Run BODY in an Org buffer holding TEXT, with `devops-lob-mode' on."
  (declare (indent 1))
  `(with-temp-buffer
     (org-mode)
     (insert ,text)
     (goto-char (point-min))
     (devops-lob-mode 1)
     (unwind-protect
         (let ((org-confirm-babel-evaluate nil))
           ,@body)
       (devops-lob-mode -1))))

(defun devops-test--call (name)
  "Run the `#+call:' to NAME in the buffer and return its result."
  (goto-char (point-min))
  (re-search-forward (format "^#\\+call: %s" (regexp-quote name)))
  (org-babel-execute-src-block nil (org-babel-lob-get-info)
                               '((:results . "silent"))))

(ert-deftest devops-lob-tools-broken-file-test ()
  "A tools file that cannot be read is an error, not a fall through."
  (devops-test--with-tools-files ((a . (devops-test--tool "t" "tool")))
    (setq org-babel-library-of-babel
          (list (cons 't (list "sh" "global" nil "" nil nil nil nil))))
    (devops-test--with-tools-buffer
        (format "* P\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n:TOOLS+: [[file:%s.missing]]\n:END:\n" a a)
      (goto-char (point-max))
      (should-error (devops-test--info-body "t") :type 'user-error))))

(ert-deftest devops-lob-tools-link-forms-test ()
  "A link may have a description or a search; a value with no link is an error."
  (devops-test--with-tools-files ((a . (devops-test--tool "t" "tool")))
    (devops-test--with-tools-buffer
        (format "* D\n:PROPERTIES:\n:TOOLS: [[file:%s][my tools]] [[file:%s::*Deploy]]\n:END:\n* Plain\n:PROPERTIES:\n:TOOLS: %s\n:END:\n" a a a)
      (re-search-forward "^\\* D")
      (should (equal (devops--lob-tool-files) (list a a)))
      (should (equal (devops-test--info-body "t") "tool"))
      (re-search-forward "^\\* Plain")
      (should-error (devops--lob-tool-files) :type 'user-error))))

(ert-deftest devops-lob-tools-target-link-test ()
  "A target: link resolves through the buffer's #+TARGET."
  (devops-test--with-tools-files ((a . (devops-test--tool "t" "tool")))
    (devops-test--with-tools-buffer
        (format "#+TARGET: box %s\n* P\n:PROPERTIES:\n:TOOLS: [[target:box:%s]]\n:END:\n"
                (file-name-directory a) (file-name-nondirectory a))
      (goto-char (point-max))
      (should (equal (devops--lob-tool-files) (list a))))))

(ert-deftest devops-lob-tools-lazy-test ()
  "The tools files are not looked at for a name the buffer has."
  (devops-test--with-tools-buffer
      (concat "* P\n:PROPERTIES:\n:TOOLS: [[file:/nonexistent/tools.org]]\n:END:\n"
              "#+name: local\n#+begin_src emacs-lisp\n(+ 1 2)\n#+end_src\n\n"
              "#+name: user\n#+begin_src emacs-lisp :var v=local()\n(* v 2)\n#+end_src\n\n"
              "#+call: local()\n\n#+call: user()\n")
    (should (equal (devops-test--call "local") 3))
    (should (equal (devops-test--call "user") 6))
    (goto-char (point-max))
    (should-error (devops-test--info-body "absent") :type 'user-error)))

(ert-deftest devops-lob-tools-tool-uses-tool-test ()
  "A tool finds another tool, in a :var and in a noweb reference."
  (devops-test--with-tools-files
      ((a . (concat
             "#+name: version\n#+begin_src emacs-lisp\n\"1.2\"\n#+end_src\n\n"
             "#+name: deploy\n#+begin_src emacs-lisp :var v=version()\n(concat \"deploy \" v)\n#+end_src\n\n"
             "#+name: woven\n#+begin_src emacs-lisp :noweb yes\n(concat \"woven \" <<version>>)\n#+end_src\n")))
    (devops-test--with-tools-buffer
        (format "* P\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n:END:\n#+call: deploy()\n\n#+call: woven()\n\n#+name: mine\n#+begin_src emacs-lisp :var v=version()\n(concat \"mine \" v)\n#+end_src\n\n#+call: mine()\n* Sibling\n#+call: other()\n" a)
      (should (equal (devops-test--call "deploy") "deploy 1.2"))
      (should (equal (devops-test--call "woven") "woven 1.2"))
      (should (equal (devops-test--call "mine") "mine 1.2"))
      (should-not org-babel-library-of-babel))))

(ert-deftest devops-lob-tools-call-position-test ()
  "A call uses the tools of its own heading, wherever point is."
  (devops-test--with-tools-files ((a . (devops-test--tool "t" "from-a"))
                                  (b . (devops-test--tool "t" "from-b")))
    (devops-test--with-tools-buffer
        (format "* A\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n:END:\n#+call: t()\n* B\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n:END:\n" a b)
      (re-search-forward "^#\\+call")
      (let ((call (org-element-at-point)))
        (goto-char (point-max))
        (should (equal (nth 1 (org-babel-lob-get-info call)) "from-a"))
        (should (equal (devops-test--info-body "t") "from-b"))))))

(ert-deftest devops-lob-tools-read-from-disk-test ()
  "A tools file is read as saved, not from a buffer visiting it."
  (devops-test--with-tools-files ((a . (devops-test--tool "t" "saved")))
    (let ((buf (find-file-noselect a)))
      (unwind-protect
          (progn
            (with-current-buffer buf
              (goto-char (point-min))
              (search-forward "saved")
              (replace-match "unsaved"))
            (should (equal (nth 1 (cdr (assq 't (devops--lob-file-entries a))))
                           "saved")))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf)))))

(ert-deftest devops-lob-capf-entries-test ()
  "Completion gets the tools of the heading at point, and no others."
  (devops-test--with-tools-files
      ((a . (concat (devops-test--tool "t" "from-a") (devops-test--tool "only-a" "x")))
       (b . (devops-test--tool "t" "from-b")))
    (devops-test--with-tools-buffer
        (format "* P\n:PROPERTIES:\n:TOOLS: [[file:%s]]\n:TOOLS+: [[file:%s]]\n:END:\n* Sibling\n" a b)
      (re-search-forward "^:END:")
      (let ((entries (devops-lob-capf-entries)))
        (should (equal (sort (mapcar (lambda (e) (symbol-name (car e))) entries)
                             #'string<)
                       '("only-a" "t")))
        (should (equal (nth 1 (cdr (assq 't entries))) "from-b")))
      (re-search-forward "^\\* Sibling")
      (should-not (devops-lob-capf-entries))
      (should-not org-babel-library-of-babel))))

(ert-deftest devops-lob-capf-entries-broken-file-test ()
  "A tools file that cannot be read does not signal during completion."
  (devops-test--with-tools-buffer
      "* P\n:PROPERTIES:\n:TOOLS: [[file:/nonexistent/tools.org]]\n:END:\n"
    (goto-char (point-max))
    (should-not (devops-lob-capf-entries))))

(ert-deftest devops-lob-capf-entries-hook-test ()
  "`devops-lob-mode' adds the entries function to the hook and removes it."
  (let (ob-call-capf-entries-functions)
    (unwind-protect
        (progn
          (devops-lob-mode 1)
          (should (memq #'devops-lob-capf-entries
                        (default-value 'ob-call-capf-entries-functions))))
      (devops-lob-mode -1))
    (should-not (memq #'devops-lob-capf-entries
                      (default-value 'ob-call-capf-entries-functions)))))

(provide 'devops-test)
