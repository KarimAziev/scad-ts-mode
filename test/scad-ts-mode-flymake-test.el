;;; scad-ts-mode-flymake-test.el --- Flymake tests -*- lexical-binding: t; -*-

;;; Commentary:

;; emacs -Q --batch -L . -l test/scad-ts-mode-flymake-test.el \
;;   -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'scad-ts-mode)

(defmacro scad-ts-mode-flymake-test--with-command (script &rest body)
  "Run BODY with SCRIPT as the OpenSCAD command in a temporary buffer."
  (declare (indent 1) (debug t))
  `(let* ((directory (make-temp-file "scad-flymake-test-" t))
          (command (expand-file-name "openscad" directory))
          (scad-ts-mode--openscad-found command)
          (scad-ts-mode-openscad-extra-args nil)
          (scad-ts-mode--flymake-evaluate t))
     (unwind-protect
         (progn
           (with-temp-file command
             (insert "#!/bin/sh\n" ,script))
           (set-file-modes command #o700)
           (with-temp-buffer
             (setq default-directory (file-name-as-directory directory))
             (insert "cube(1);\ncube(2);\n")
             (cl-letf (((symbol-function 'scad-ts-mode--write-current-buffer)
                        (lambda (file)
                          (write-region (point-min) (point-max) file nil 'silent))))
               (unwind-protect (progn ,@body)
                 (when (and scad-ts-mode--flymake-proc
                            (process-live-p scad-ts-mode--flymake-proc))
                   (let ((proc scad-ts-mode--flymake-proc))
                     (setq scad-ts-mode--flymake-proc nil)
                     (delete-process proc)))))))
       (delete-directory directory t))))

(defun scad-ts-mode-flymake-test--wait (predicate)
  "Wait at most three seconds for PREDICATE to return non-nil."
  (let ((deadline (+ (float-time) 3)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.01))
    (should (funcall predicate))))

(ert-deftest scad-ts-mode-flymake-test-streaming-and-cancellation ()
  "Report before exit, deduplicate warnings, and ignore cancelled runs."
  (scad-ts-mode-flymake-test--with-command
      (concat "printf 'WARNING: repeated in file %s, line 2\n' \"$3\"\n"
              "printf 'WARNING: repeated in file %s, line 2\n' \"$3\"\n"
              "exec sleep 30\n")
    (let (reports second-reports)
      (scad-ts-mode-flymake (lambda (&rest args) (push args reports)))
      (scad-ts-mode-flymake-test--wait (lambda () reports))
      (should (process-live-p scad-ts-mode--flymake-proc))
      (let* ((old-proc scad-ts-mode--flymake-proc)
             (infile (nth 3 (process-command old-proc)))
             (diag (caaar reports))
             (count (length reports)))
        (should (= (length (caar reports)) 1))
        (should (eq (flymake-diagnostic-buffer diag) (current-buffer)))
        (should (= (flymake-diagnostic-beg diag) 10))
        (scad-ts-mode-flymake (lambda (&rest args) (push args second-reports)))
        (scad-ts-mode-flymake-test--wait (lambda () second-reports))
        (should (= count (length reports)))
        (should-not (process-live-p old-proc))
        (should-not (file-exists-p infile))))))

(ert-deftest scad-ts-mode-flymake-test-syntax-error ()
  "Nonzero exits retain parser errors, including a final unterminated line."
  (scad-ts-mode-flymake-test--with-command
      "printf 'ERROR: Parser error: syntax error in file %s, line 1' \"$3\"\nexit 1\n"
    (let (reports)
      (scad-ts-mode-flymake (lambda (&rest args) (push args reports)))
      (let ((infile (nth 3 (process-command scad-ts-mode--flymake-proc))))
        (scad-ts-mode-flymake-test--wait (lambda () (not (process-live-p scad-ts-mode--flymake-proc))))
        (should-not (file-exists-p infile))
        (let ((diag (caaar reports)))
          (should (eq (flymake-diagnostic-type diag) :error))
          (should (equal (string-trim (flymake-diagnostic-text diag)) "Parser error: syntax error")))))))

(ert-deftest scad-ts-mode-flymake-test-command-failure ()
  "Command failures without source diagnostics explain why checking failed."
  (scad-ts-mode-flymake-test--with-command
      "printf 'unrecognized option: --bad\n' >&2\nexit 2\n"
    (let (report)
      (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
      (scad-ts-mode-flymake-test--wait (lambda () report))
      (should (eq (car report) :panic))
      (should (string-match-p "unrecognized option" (plist-get (cdr report) :explanation))))))

(ert-deftest scad-ts-mode-flymake-test-clean-exit ()
  "A clean check reports an empty diagnostic list."
  (scad-ts-mode-flymake-test--with-command "exit 0\n"
    (let (reports)
      (scad-ts-mode-flymake (lambda (&rest args) (push args reports)))
      (scad-ts-mode-flymake-test--wait (lambda () reports))
      (should (equal reports '((nil)))))))

(ert-deftest scad-ts-mode-flymake-test-included-file ()
  "Included-file diagnostics preserve filenames with commas and line numbers."
  (scad-ts-mode-flymake-test--with-command "exit 0\n"
    (let ((included (expand-file-name "stand,off.scad")))
      (with-temp-file included (insert "cube(1);\n"))
      (let ((diag (scad-ts-mode--flymake-diagnostic
                   "WARNING: undefined operation in file stand,off.scad, line 29"
                   (current-buffer) "/tmp/source.scad" default-directory)))
        (should (file-equal-p (flymake-diagnostic-buffer diag) included))
        (should (equal (flymake-diagnostic-beg diag) '(29 . 1)))
        (should (eq (flymake-diagnostic-type diag) :warning))))))

(ert-deftest scad-ts-mode-flymake-test-split-output ()
  "A diagnostic may arrive in multiple process output chunks."
  (scad-ts-mode-flymake-test--with-command
      "printf 'WARNING: split'\nsleep 0.05\nprintf ' message in file %s, line 1\n' \"$3\"\n"
    (let (reports)
      (scad-ts-mode-flymake (lambda (&rest args) (push args reports)))
      (scad-ts-mode-flymake-test--wait (lambda () (not (process-live-p scad-ts-mode--flymake-proc))))
      (should (equal (string-trim (flymake-diagnostic-text (caaar reports))) "split message")))))

(ert-deftest scad-ts-mode-flymake-test-crlf-and-narrowing ()
  "Temporary-file locations use absolute line numbers in narrowed buffers."
  (scad-ts-mode-flymake-test--with-command "exit 0\n"
    (let ((infile (make-temp-file "scad-flymake-source-" nil ".scad")))
      (unwind-protect
          (progn
            (narrow-to-region 10 (point-max))
            (let ((diag (scad-ts-mode--flymake-diagnostic
                         (format "WARNING: example, in file %s, line 1\r"
                                 (file-name-nondirectory infile))
                         (current-buffer) infile default-directory)))
              (should (eq (flymake-diagnostic-buffer diag) (current-buffer)))
              (should (= (flymake-diagnostic-beg diag) 1))
              (should (equal (string-trim (flymake-diagnostic-text diag))
                             "example"))
              (should (= (point-min) 10))))
        (delete-file infile)))))

(ert-deftest scad-ts-mode-flymake-test-timeout ()
  "Stop a silent process even if resident memory information is unavailable."
  (scad-ts-mode-flymake-test--with-command "exec sleep 30\n"
    (let ((scad-ts-mode-flymake-evaluation-timeout 0.05) report)
      (cl-letf (((symbol-function 'process-attributes) (lambda (_) nil)))
        (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
        (let ((proc scad-ts-mode--flymake-proc)
              (infile (nth 3 (process-command scad-ts-mode--flymake-proc))))
          (scad-ts-mode-flymake-test--wait (lambda () report))
          (should-not (process-live-p proc))
          (should-not (file-exists-p infile))
          (should (eq (process-filter proc) #'ignore))
          (should (eq (process-sentinel proc) #'ignore))
          (should (string-match-p "time limit exceeded"
                                  (flymake-diagnostic-text (caar report)))))))))

(ert-deftest scad-ts-mode-flymake-test-memory-limit ()
  "Stop on a high resident memory sample without allocating excessive memory."
  (scad-ts-mode-flymake-test--with-command "exec sleep 30\n"
    (let ((scad-ts-mode-flymake-memory-limit 10) report)
      (cl-letf (((symbol-function 'process-attributes)
                 (lambda (_) '((rss . 11264)))))
        (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
        (scad-ts-mode-flymake-test--wait (lambda () report))
        (should-not (process-live-p scad-ts-mode--flymake-proc))
        (should (string-match-p "10 MiB memory threshold exceeded"
                                (flymake-diagnostic-text (caar report))))))))

(ert-deftest scad-ts-mode-flymake-test-timeout-preserves-diagnostics ()
  "A stopped check retains diagnostics and explains that checking is incomplete."
  (scad-ts-mode-flymake-test--with-command
      "printf 'WARNING: example in file %s, line 1\n' \"$3\"\nexec sleep 30\n"
    (let ((scad-ts-mode-flymake-evaluation-timeout 0.2) report)
      (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
      (scad-ts-mode-flymake-test--wait
       (lambda () (not (process-live-p scad-ts-mode--flymake-proc))))
      (should (= (length (car report)) 2))
      (should (string-match-p "example" (flymake-diagnostic-text (caar report))))
      (should (string-match-p "incomplete"
                              (flymake-diagnostic-text (cadar report)))))))

(ert-deftest scad-ts-mode-flymake-test-output-limit ()
  "Stop excessive output even when it contains no newline."
  (scad-ts-mode-flymake-test--with-command
      "printf 'abcdefghijklmnop'\nexec sleep 30\n"
    (let ((scad-ts-mode--flymake-output-limit 8) report)
      (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
      (scad-ts-mode-flymake-test--wait (lambda () report))
      (should-not (process-live-p scad-ts-mode--flymake-proc))
      (should (string-match-p "output limit exceeded"
                              (flymake-diagnostic-text (caar report)))))))

(ert-deftest scad-ts-mode-flymake-test-buffer-lifecycle ()
  "Closing a buffer or changing its major mode cancels its check."
  (dolist (action '(kill-buffer fundamental-mode))
    (scad-ts-mode-flymake-test--with-command "exec sleep 30\n"
      ;; `with-temp-buffer' suppresses buffer hooks on recent Emacs versions.
      (let ((buffer (generate-new-buffer " *scad-flymake-lifecycle*")) reports)
        (unwind-protect
            (with-current-buffer buffer
              (insert "cube(1);\n")
              (scad-ts-mode-flymake (lambda (&rest args) (push args reports)))
              (let ((proc scad-ts-mode--flymake-proc)
                    (infile (nth 3 (process-command scad-ts-mode--flymake-proc))))
                (funcall action)
                (should-not (process-live-p proc))
                (should-not (file-exists-p infile))
                (should-not reports)))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest scad-ts-mode-flymake-test-disable ()
  "Disabling Flymake or its SCAD backend cancels the subprocess."
  (dolist (action '(scad-ts-mode-disable-flymake
                   (lambda () (flymake-mode -1))))
    (scad-ts-mode-flymake-test--with-command "exec sleep 30\n"
      (let (reports)
        (scad-ts-mode-flymake (lambda (&rest args) (push args reports)))
        (let ((proc scad-ts-mode--flymake-proc))
          (funcall action)
          (should-not (process-live-p proc))
          (should-not reports))))))

(ert-deftest scad-ts-mode-flymake-test-syntax-driver ()
  "Automatic checks use a driver and remove all temporary files on cancellation."
  (scad-ts-mode-flymake-test--with-command "exec sleep 30\n"
    (let ((scad-ts-mode--flymake-evaluate nil))
      (scad-ts-mode-flymake #'ignore)
      (let* ((proc scad-ts-mode--flymake-proc)
             (driver (nth 3 (process-command proc)))
             (output (nth 2 (process-command proc)))
             (source (concat (file-name-sans-extension output) ".scad")))
        (should-not (equal driver source))
        (should (equal (with-temp-buffer
                         (insert-file-contents driver)
                         (buffer-string))
                       (format "use <%s>\n" (file-name-nondirectory source))))
        (should (equal (with-temp-buffer
                         (insert-file-contents source)
                         (buffer-string))
                       "cube(1);\ncube(2);\n"))
        (scad-ts-mode--flymake-stop)
        (dolist (file (list driver output source))
          (should-not (file-exists-p file)))))))

(ert-deftest scad-ts-mode-flymake-test-evaluation-command ()
  "An explicit check enables Flymake; subsequent checks use the syntax driver."
  (scad-ts-mode-flymake-test--with-command
      "printf 'WARNING: runtime example in file %s, line 1\n' \"$3\"\n"
    (let ((scad-ts-mode--flymake-evaluate nil)
          (flymake-no-changes-timeout nil))
      (setq-local major-mode 'scad-ts-mode)
      (setq-local flymake-diagnostic-functions nil)
      (scad-ts-mode-flymake-check-evaluation)
      (should flymake-mode)
      (should-not scad-ts-mode--flymake-evaluate)
      (let* ((proc scad-ts-mode--flymake-proc)
             (command (process-command proc)))
        (should (equal (nth 3 command)
                       (concat (file-name-sans-extension (nth 2 command)) ".scad")))
        (scad-ts-mode-flymake-test--wait (lambda () (not (process-live-p proc))))
        (should (member 'scad-ts-mode-flymake (flymake-reporting-backends)))
        (should (string-match-p "runtime example"
                                (flymake-diagnostic-text (car (flymake-diagnostics))))))
      (flymake-start nil)
      (let* ((proc scad-ts-mode--flymake-proc)
             (driver (nth 3 (process-command proc))))
        (should (string-suffix-p "-driver.scad" driver))
        (scad-ts-mode--flymake-stop))
      (flymake-mode -1))))

(ert-deftest scad-ts-mode-flymake-test-syntax-timeout ()
  "Automatic checks use their syntax timeout independently of evaluation."
  (scad-ts-mode-flymake-test--with-command "exec sleep 30\n"
    (let ((scad-ts-mode--flymake-evaluate nil)
          (scad-ts-mode-flymake-timeout 0.05)
          (scad-ts-mode-flymake-evaluation-timeout 30)
          report)
      (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
      (let ((driver (nth 3 (process-command scad-ts-mode--flymake-proc))))
        (scad-ts-mode-flymake-test--wait (lambda () report))
        (should-not (file-exists-p driver))
        (should (string-match-p "time limit exceeded"
                                (flymake-diagnostic-text (caar report))))))))

(ert-deftest scad-ts-mode-flymake-test-openscad-check-kinds ()
  "OpenSCAD parses unsaved source without evaluating its top-level expressions."
  (let ((openscad (executable-find scad-ts-mode-openscad-command)))
    (skip-unless openscad)
    (scad-ts-mode-flymake-test--with-command "exit 0\n"
      (let ((scad-ts-mode--openscad-found openscad))
        (erase-buffer)
        (insert "cube(unknown_size);\nassert(false, \"runtime assertion\");\n")
        (dolist (evaluate '(nil t))
          (let ((scad-ts-mode--flymake-evaluate evaluate) report)
            (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
            (scad-ts-mode-flymake-test--wait
             (lambda () (not (process-live-p scad-ts-mode--flymake-proc))))
            (if (not evaluate)
                (should (equal report '(nil)))
              (should (seq-some (lambda (diag)
                                  (string-match-p "unknown_size"
                                                  (flymake-diagnostic-text diag)))
                                (car report)))
              (should (seq-some (lambda (diag)
                                  (string-match-p "runtime assertion"
                                                  (flymake-diagnostic-text diag)))
                                (car report))))))
        (erase-buffer)
        (insert "module example() {\n  cube(;\n}\n")
        (let ((scad-ts-mode--flymake-evaluate nil) report)
          (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
          (scad-ts-mode-flymake-test--wait
           (lambda () (not (process-live-p scad-ts-mode--flymake-proc))))
          (let ((diag (caar report)))
            (should (eq (flymake-diagnostic-type diag) :error))
            (should (eq (flymake-diagnostic-buffer diag) (current-buffer)))
            (should (= (flymake-diagnostic-beg diag) 22))))))))

(ert-deftest scad-ts-mode-flymake-test-openscad-relative-include ()
  "Syntax checking resolves relative includes and preserves their error locations."
  (let ((openscad (executable-find scad-ts-mode-openscad-command)))
    (skip-unless openscad)
    (scad-ts-mode-flymake-test--with-command "exit 0\n"
      (let ((scad-ts-mode--openscad-found openscad)
            (scad-ts-mode--flymake-evaluate nil)
            (included (expand-file-name "dependencies/config.scad"))
            report)
        (make-directory (file-name-directory included))
        (with-temp-file included (insert "function broken() = ;\n"))
        (erase-buffer)
        (insert "include <dependencies/config.scad>\n")
        (scad-ts-mode-flymake (lambda (&rest args) (setq report args)))
        (scad-ts-mode-flymake-test--wait
         (lambda () (not (process-live-p scad-ts-mode--flymake-proc))))
        (let ((diag (caar report)))
          (should (eq (flymake-diagnostic-type diag) :error))
          (should (file-equal-p (flymake-diagnostic-buffer diag) included))
          (should (equal (flymake-diagnostic-beg diag) '(1 . 1))))))))

(provide 'scad-ts-mode-flymake-test)
;;; scad-ts-mode-flymake-test.el ends here
