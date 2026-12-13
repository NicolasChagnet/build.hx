;; Background process management for build.hx.
;;
;; Each process writes stdout and stderr to a log file. A persistent input port
;; reads new lines from that file, so the picker can show output without
;; blocking the editor or streaming through PID-specific OS APIs.

(require-builtin steel/process)
(require-builtin steel/time)
(require "steel/result")

(provide BuildProcess
         BuildProcess-id
         BuildProcess-label
         BuildProcess-command
         BuildProcess-child
         BuildProcess-log-path
         BuildProcess-pid-path
         BuildProcess-kill-path
         BuildProcess-port
         BuildProcess-status
         BuildProcess-lines
         start-background-process!
         stop-background-process!
         stop-all-processes!
         force-kill-process!
         drain-process!
         process-running?
         all-processes
         remove-process!)

(struct BuildProcess (id label command child log-path pid-path kill-path port status lines))

(define *process-counter* 0)
(define *processes* '())

(define *max-stored-lines* 2000)

(define (all-processes)
  *processes*)

(define (process-running? process)
  (equal? (unbox (BuildProcess-status process)) 'running))

(define (shell-quote text)
  (string-append "'" (string-replace text "'" "'\\''") "'"))

(define (write-kill-script! path pid-path)
  (let ([output (with-handler (lambda (_) #f)
                  (open-output-file path #:exists 'truncate))])
    (when output
      (write-string
        (string-append
          "exec >/dev/null 2>&1\n"
          "pid=$(cat " (shell-quote pid-path) " 2>/dev/null)\n"
          "[ -n \"$pid\" ] || exit 0\n"
          "collect_tree() { echo \"$1\"; "
          "for c in $(pgrep -P \"$1\" 2>/dev/null); do "
          "collect_tree \"$c\"; done; }\n"
          "pids=$(collect_tree \"$pid\")\n"
          "kill -TERM $pids 2>/dev/null\n"
          "sleep 1\n"
          "kill -KILL $pids 2>/dev/null\n")
        output)
      (close-output-port output))))

(define (unique-base id)
  (string-append "/tmp/build-hx-"
                 (local-time/now! "%Y%m%d%H%M%S")
                 "-"
                 (number->string id)))

(define (trim-line line)
  (trim-end-matches (trim-end-matches line "\n") "\r"))

(define (read-new-lines port)
  (let loop ([line (read-line-from-port port)] [lines '()])
    (if (eof-object? line)
        (reverse lines)
        (loop (read-line-from-port port) (cons (trim-line line) lines)))))

(define (trim-stored-lines lines)
  (if (> (length lines) *max-stored-lines*)
      (list-tail lines (- (length lines) *max-stored-lines*))
      lines))

(define (exit-marker id)
  (string-append "[build.hx " (number->string id) " exit "))

;; Reads new output into the process state and detects the wrapper's exit
;; marker. Returns the number of new lines.
(define (drain-process! process)
  (let ([new-lines (read-new-lines (BuildProcess-port process))])
    (when (not (null? new-lines))
      (set-box! (BuildProcess-lines process)
                (trim-stored-lines
                  (append (unbox (BuildProcess-lines process)) new-lines)))
      (for-each
        (lambda (line)
          (when (and (process-running? process)
                     (starts-with? line (exit-marker (BuildProcess-id process))))
            (set-box! (BuildProcess-status process) 'stopped)))
        new-lines))
    (length new-lines)))

(define (start-background-process! label shell-command root)
  (let* ([id (+ *process-counter* 1)]
         [base (unique-base id)]
         [log-path (string-append base ".log")]
         [pid-path (string-append base ".pid")]
         [kill-path (string-append base ".kill")]
         [output (with-handler (lambda (_) #f)
                   (open-output-file log-path #:exists 'truncate))]
         [script (string-append
                   "exec >> " (shell-quote log-path) " 2>&1; "
                   "echo $$ > " (shell-quote pid-path) "; "
                   "{ " shell-command " ; } < /dev/null; "
                   "echo \"[build.hx " (number->string id) " exit $?]\"")])
    (cond
      [(not output) #f]
      [else
       (close-output-port output)
       (write-kill-script! kill-path pid-path)
       (let* ([port (open-input-file log-path)]
              [result (with-handler
                        (lambda (_) #f)
                        (spawn-process
                          (with-current-dir
                            (command "/bin/sh" (list "-c" script))
                            root)))])
         (cond
           [(and result (Ok? result))
            (set! *process-counter* id)
            (let ([process (BuildProcess id label shell-command
                                         (box (Ok->value result))
                                         log-path pid-path kill-path port
                                         (box 'running) (box '()))])
              (set! *processes* (append *processes* (list process)))
              process)]
           [else
            (close-input-port port)
            (with-handler (lambda (_) #f) (delete-file! log-path))
            (with-handler (lambda (_) #f) (delete-file! kill-path))
            #f]))])))

;; Signals the whole process tree, so child processes such as the node process
;; behind npm are stopped too. The shell helper reads the PID that the wrapper
;; wrote to the pid file.
(define (stop-background-process! process)
  (when (process-running? process)
    (set-box! (BuildProcess-status process) 'killed)
    (with-handler
      (lambda (_) #f)
      (spawn-process
        (command "/bin/sh" (list (BuildProcess-kill-path process)))))
    (drain-process! process)))

(define (stop-all-processes!)
  (for-each stop-background-process! (all-processes)))

(define (force-kill-process! process)
  (let ([child (unbox (BuildProcess-child process))])
    (when child
      (with-handler (lambda (_) #f) (kill child))
      (set-box! (BuildProcess-child process) #f))))

(define (remove-process! process)
  (when (not (process-running? process))
    (set! *processes*
          (filter (lambda (candidate)
                    (not (= (BuildProcess-id candidate)
                            (BuildProcess-id process))))
                  *processes*))
    (with-handler (lambda (_) #f)
      (close-input-port (BuildProcess-port process)))
    (with-handler (lambda (_) #f)
      (delete-file! (BuildProcess-log-path process)))
    (with-handler (lambda (_) #f)
      (delete-file! (BuildProcess-pid-path process)))
    (with-handler (lambda (_) #f)
      (delete-file! (BuildProcess-kill-path process)))))
