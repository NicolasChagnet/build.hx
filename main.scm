;; A command picker for Helix.
;;
;; Commands come from three places:
;; - commands registered with `build-add-command!` (for example in `init.scm`)
;; - a `.build-commands` file in the working directory
;; - build files detected in the working directory (`Makefile`, `justfile`,
;;   `Cargo.toml`, `package.json`, and others)
;;
;; Commands marked as background run as detached processes. Their output is
;; written to a log file and shown in a live view that can stop the process.

(require "discovery.scm")
(require "background.scm")
(require "helix/components.scm")
(require "helix/editor.scm")
(require "helix/misc.scm")
(require "helix/static.scm")
(require (prefix-in helix. "helix/commands.scm"))

(provide build-picker
         build-processes
         build-run
         build-add-command!)

(struct BuildPickerState (mode items filtered query index rows))
(struct BuildOutputState (process active scroll))

(define *user-commands* '())
(define *output-state* (box #f))

;;@doc
;;Adds a command to the build picker.
;;
;;The optional third argument runs the command as a background process.
;;
;;```scheme
;;(build-add-command! "Deploy staging" "just deploy staging")
;;(build-add-command! "Dev server" "npm run dev" #true)
;;```
(define (build-add-command! label command [background #f])
  (set! *user-commands*
        (append *user-commands* (list (list label command background))))
  void)

(define (build-all-commands)
  (let ([root (or (get-helix-cwd) ".")])
    (dedupe-commands
      (append *user-commands* (discover-commands root)))))

(define (build-command-background? item)
  (and (> (length item) 2) (equal? (caddr item) #t)))

;; ---------------------------------------------------------------------------
;; Shared picker state

(define (build-item-label mode item)
  (if (equal? mode 'processes)
      (BuildProcess-label item)
      (car item)))

(define (build-item-command mode item)
  (if (equal? mode 'processes)
      (BuildProcess-command item)
      (cadr item)))

(define (build-item-text mode item)
  (let ([base (string-append (build-item-label mode item)
                             " "
                             (build-item-command mode item))])
    (if (equal? mode 'processes)
        (string-append base " "
                       (symbol->string (unbox (BuildProcess-status item))))
        base)))

(define (build-matches? mode item query)
  (or (string=? query "")
      (string-contains? (string-downcase (build-item-text mode item)) query)))

(define (build-apply-filter! state)
  (let* ([mode (BuildPickerState-mode state)]
         [query (string-downcase (unbox (BuildPickerState-query state)))]
         [items (filter (lambda (item) (build-matches? mode item query))
                        (unbox (BuildPickerState-items state)))])
    (set-box! (BuildPickerState-filtered state) items)
    (set-box! (BuildPickerState-index state) 0)))

(define (build-append-query! state text)
  (set-box! (BuildPickerState-query state)
            (string-append (unbox (BuildPickerState-query state)) text))
  (build-apply-filter! state))

(define (build-backspace! state)
  (let ([query (unbox (BuildPickerState-query state))])
    (when (> (string-length query) 0)
      (set-box! (BuildPickerState-query state)
                (substring query 0 (- (string-length query) 1)))
      (build-apply-filter! state))))

(define (build-move! state delta)
  (let* ([items (unbox (BuildPickerState-filtered state))]
         [last (max 0 (- (length items) 1))]
         [index (max 0 (min last (+ (unbox (BuildPickerState-index state)) delta)))])
    (set-box! (BuildPickerState-index state) index)))

(define (build-selected-item state)
  (let* ([items (unbox (BuildPickerState-filtered state))]
         [index (unbox (BuildPickerState-index state))])
    (and (not (null? items))
         (< index (length items))
         (list-ref items index))))

;; ---------------------------------------------------------------------------
;; Running commands

;; `run-shell-command` reports only one stream and drops output when the
;; command fails. Wrapping the command merges both streams and adds the exit
;; status, so build errors stay readable in the output popup.
(define (build-shell-command command)
  (string-append "{ " command " ; } 2>&1; __build_status=$?; "
                 "echo \"[exit $__build_status]\""))

(define (build-run-foreground! command)
  (set-status! (string-append "build: " command))
  (enqueue-thread-local-callback
    (lambda () (helix.run-shell-command (build-shell-command command)))))

(define (build-start-background! label command)
  (let ([process (start-background-process! label command (or (get-helix-cwd) "."))])
    (if process
        (begin
          (set-status! (string-append "build: started " label))
          (build-open-output! process))
        (set-status! (string-append "build: could not start " command)))))

(define (build-start-background-selected! state)
  (let ([item (and (equal? (BuildPickerState-mode state) 'commands)
                   (build-selected-item state))])
    (when item
      (let ([label (car item)]
            [command (cadr item)])
        (enqueue-thread-local-callback
          (lambda () (build-start-background! label command)))))))

(define (build-activate-selected! state)
  (let ([item (build-selected-item state)])
    (when item
      (cond
        [(equal? (BuildPickerState-mode state) 'processes)
         (enqueue-thread-local-callback
           (lambda () (build-open-output! item)))]
        [(build-command-background? item)
         (enqueue-thread-local-callback
           (lambda () (build-start-background! (car item) (cadr item))))]
        [else (build-run-foreground! (cadr item))]))))

;; ---------------------------------------------------------------------------
;; Picker rendering

(define (build-prompt mode)
  (if (equal? mode 'processes) "processes> " "build> "))

(define (build-footer mode)
  (if (equal? mode 'processes)
      "Enter output | Ctrl-k stop | Ctrl-d dismiss | Esc close"
      "Enter run | Ctrl-b background | Ctrl-t tasks | Esc close | type to filter"))

;; The popup size is fixed when it opens, so filtering never leaves a stale
;; border behind when the list shrinks.
(define (build-layout state rect)
  (let* ([screen-width (area-width rect)]
         [screen-height (area-height rect)]
         [total (length (unbox (BuildPickerState-items state)))]
         [max-rows (max 1 (- screen-height 7))]
         [saved (unbox (BuildPickerState-rows state))]
         [rows (min max-rows (if saved saved (min total max-rows)))]
         [width (max 10 (min 96 (max 10 (- screen-width 4))))]
         [height (+ rows 4)]
         [x (max 0 (quotient (- screen-width width) 2))]
         [y (max 0 (quotient (- screen-height height) 2))])
    (set-box! (BuildPickerState-rows state) rows)
    (list x y width height rows)))

(define (build-fit text width)
  (if (<= (string-length text) width)
      text
      (substring text 0 (max 0 width))))

(define (build-item-line mode item)
  (let ([label (build-item-label mode item)]
        [command (build-item-command mode item)])
    (cond
      [(equal? mode 'processes)
       (let* ([status (unbox (BuildProcess-status item))]
              [mark (cond [(equal? status 'running) "*"]
                          [(equal? status 'stopped) "-"]
                          [else "!"])])
         (string-append mark " " label "  " command "  "
                        (symbol->string status)))]
      [(build-command-background? item)
       (string-append "& " label (if (string=? label command)
                                     ""
                                     (string-append "  " command)))]
      [else
       (string-append "  " label (if (string=? label command)
                                     ""
                                     (string-append "  " command)))])))

(define (build-render-row mode frame x y width item selected?)
  (let* ([row (area x y width 1)]
         [prefix (if selected? "> " "  ")]
         [text (string-append prefix
                              (build-fit (build-item-line mode item) (- width 2)))])
    (if selected?
        (let ([selection (theme-scope "ui.selection")])
          (buffer/clear-with frame row selection)
          (frame-set-string! frame x y text selection))
        (let ([text-style (theme-scope "ui.text")])
          (buffer/clear-with frame row (theme-scope "ui.menu"))
          (frame-set-string! frame x y text text-style)))))

(define (build-picker-render state rect frame)
  (let* ([mode (BuildPickerState-mode state)]
         [layout (build-layout state rect)]
         [x (list-ref layout 0)]
         [y (list-ref layout 1)]
         [width (list-ref layout 2)]
         [height (list-ref layout 3)]
         [rows (list-ref layout 4)]
         [outer (area x y width height)]
         [inner-x (+ x 1)]
         [inner-y (+ y 1)]
         [inner-width (- width 2)]
         [query (unbox (BuildPickerState-query state))]
         [index (unbox (BuildPickerState-index state))]
         [filtered (unbox (BuildPickerState-filtered state))]
         [start (max 0 (- index (- rows 1)))]
         [prompt (build-prompt mode)])
    (buffer/clear frame outer)
    (block/render frame outer
                  (make-block (theme-scope "ui.menu")
                              (theme-scope "ui.popup")
                              "all" "rounded"))
    (buffer/clear-with frame (area inner-x inner-y inner-width 1)
                       (theme-scope "ui.menu"))
    (frame-set-string! frame inner-x inner-y
                       (build-fit (string-append prompt query) inner-width)
                       (theme-scope "ui.text"))
    (when (null? filtered)
      (buffer/clear-with frame (area inner-x (+ inner-y 1) inner-width 1)
                         (theme-scope "ui.menu"))
      (frame-set-string! frame inner-x (+ inner-y 1)
                         (build-fit "No matches" inner-width)
                         (theme-scope "ui.text")))
    (let loop ([items (if (>= start (length filtered))
                          '()
                          (list-tail filtered start))]
               [row 0]
               [absolute start])
      (when (and (not (null? items)) (< row rows))
        (build-render-row mode frame inner-x (+ inner-y row 1) inner-width
                          (car items) (= absolute index))
        (loop (cdr items) (+ row 1) (+ absolute 1))))
    (frame-set-string! frame inner-x (+ inner-y rows 1)
                       (build-fit (build-footer mode) inner-width)
                       (theme-scope "ui.text"))))

(define (build-picker-cursor state rect)
  (let* ([layout (build-layout state rect)]
         [x (list-ref layout 0)]
         [y (list-ref layout 1)]
         [width (list-ref layout 2)]
         [query (unbox (BuildPickerState-query state))]
         [column (+ x 1 (string-length (build-prompt (BuildPickerState-mode state)))
                    (string-length query))])
    (position (+ y 1) (min column (+ x width -2)))))

;; ---------------------------------------------------------------------------
;; Process actions from the picker

(define (build-stop-process! process)
  (when (process-running? process)
    (stop-background-process! process)
    (enqueue-thread-local-callback-with-delay
      1500 (lambda () (force-kill-process! process)))
    (set-status! (string-append "build: stopped " (BuildProcess-label process)))))

(define (build-stop-selected-process! state)
  (let ([process (build-selected-item state)])
    (when process (build-stop-process! process))))

(define (build-dismiss-selected-process! state)
  (let ([process (build-selected-item state)])
    (when (and process (not (process-running? process)))
      (remove-process! process)
      (set-box! (BuildPickerState-items state) (all-processes))
      (build-apply-filter! state))))

(define (build-picker-handle-event state event)
  (let ([mode (BuildPickerState-mode state)])
    (cond
      [(key-event-escape? event) event-result/close]
      [(key-event-up? event) (build-move! state -1) event-result/consume]
      [(key-event-down? event) (build-move! state 1) event-result/consume]
      [(key-event-page-up? event) (build-move! state -8) event-result/consume]
      [(key-event-page-down? event) (build-move! state 8) event-result/consume]
      [(key-event-enter? event)
       (if (build-selected-item state)
           (begin
             (build-activate-selected! state)
             event-result/close)
           event-result/ignore)]
      [(paste-event? event)
       (build-append-query! state (or (paste-event-string event) ""))
       event-result/consume]
      [(key-event-backspace? event)
       (build-backspace! state)
       event-result/consume]
      [else
       (let ([char (key-event-char event)]
             [modifier (key-event-modifier event)])
         (cond
           [(not (char? char)) event-result/ignore]
           [(equal? modifier key-modifier-ctrl)
            (cond
              [(or (equal? char #\n) (equal? char #\j))
               (build-move! state 1)
               event-result/consume]
              [(equal? char #\p)
               (build-move! state -1)
               event-result/consume]
              [(and (equal? mode 'commands) (equal? char #\k))
               (build-move! state -1)
               event-result/consume]
              [(and (equal? mode 'processes) (equal? char #\k))
               (build-stop-selected-process! state)
               event-result/consume]
              [(and (equal? mode 'processes) (equal? char #\d))
               (build-dismiss-selected-process! state)
               event-result/consume]
              [(and (equal? mode 'commands) (equal? char #\b))
               (if (build-selected-item state)
                   (begin
                     (build-start-background-selected! state)
                     event-result/close)
                   event-result/ignore)]
              [(and (equal? mode 'commands) (equal? char #\t))
               (enqueue-thread-local-callback (lambda () (build-processes)))
               event-result/consume]
              [(equal? char #\c) event-result/close]
              [else event-result/ignore])]
           [(or (not modifier)
                (equal? modifier 0)
                (equal? modifier key-modifier-shift))
            (build-append-query! state (string char))
            event-result/consume]
           [else event-result/ignore]))])))

;; ---------------------------------------------------------------------------
;; Output view

(define (build-output-poll state)
  (when (unbox (BuildOutputState-active state))
    (let* ([process (BuildOutputState-process state)]
           [new-lines (drain-process! process)]
           [scroll (unbox (BuildOutputState-scroll state))])
      (when (> scroll 0)
        (set-box! (BuildOutputState-scroll state) (+ scroll new-lines)))
      (when (process-running? process)
        (enqueue-thread-local-callback-with-delay
          200 (lambda () (build-output-poll state)))))))

(define (build-open-output! process)
  (let ([previous (unbox *output-state*)])
    (when (and previous (unbox (BuildOutputState-active previous)))
      (set-box! (BuildOutputState-active previous) #f)
      (with-handler (lambda (_) #f)
        (pop-last-component-by-name! "build-output"))))
  (let ([state (BuildOutputState process (box #t) (box 0))])
    (set-box! *output-state* state)
    (push-component!
      (new-component! "build-output"
                      state
                      build-output-render
                      (hash "handle_event" build-output-handle-event)))
    (build-output-poll state)))

(define (build-close-output! state)
  (set-box! (BuildOutputState-active state) #f)
  (set-box! *output-state* #f)
  event-result/close)

(define (build-output-render state rect frame)
  (let* ([screen-width (area-width rect)]
         [screen-height (area-height rect)]
         [width (max 20 (min 140 (- screen-width 4)))]
         [height (max 8 (- screen-height 3))]
         [x (max 0 (quotient (- screen-width width) 2))]
         [y (max 0 (quotient (- screen-height height) 2))]
         [outer (area x y width height)]
         [inner-x (+ x 1)]
         [inner-y (+ y 1)]
         [inner-width (- width 2)]
         [visible (max 1 (- height 4))]
         [process (BuildOutputState-process state)]
         [status (unbox (BuildProcess-status process))]
         [lines (unbox (BuildProcess-lines process))]
         [total (length lines)]
         [max-scroll (max 0 (- total visible))]
         [scroll (min (unbox (BuildOutputState-scroll state)) max-scroll)]
         [end (max 0 (- total scroll))]
         [start (max 0 (- end visible))]
         [shown (if (>= start total)
                    '()
                    (take (list-tail lines start)
                          (min visible (- total start))))]
         [text-style (theme-scope "ui.text")]
         [menu-style (theme-scope "ui.menu")]
         [footer (if (process-running? process)
                     "Esc close | x stop | Up/Down scroll | End tail"
                     "Esc close | Up/Down scroll | End tail")])
    (set-box! (BuildOutputState-scroll state) scroll)
    (buffer/clear frame outer)
    (block/render frame outer
                  (make-block menu-style (theme-scope "ui.popup") "all" "rounded"))
    (buffer/clear-with frame (area inner-x inner-y inner-width 1) menu-style)
    (frame-set-string! frame inner-x inner-y
                       (build-fit (string-append (BuildProcess-label process)
                                                 "  [" (symbol->string status) "]")
                                  inner-width)
                       text-style)
    (let loop ([items shown] [row 0])
      (when (< row visible)
        (let ([line (area inner-x (+ inner-y row 1) inner-width 1)])
          (buffer/clear-with frame line menu-style)
          (when (not (null? items))
            (frame-set-string! frame inner-x (+ inner-y row 1)
                               (build-fit (car items) inner-width)
                               text-style)))
        (loop (if (null? items) items (cdr items)) (+ row 1))))
    (buffer/clear-with frame (area inner-x (+ inner-y (- height 3)) inner-width 1)
                       menu-style)
    (frame-set-string! frame inner-x (+ inner-y (- height 3))
                       (build-fit footer inner-width)
                       text-style)))

(define (build-output-handle-event state event)
  (let ([char (key-event-char event)]
        [modifier (key-event-modifier event)])
    (cond
      [(key-event-escape? event) (build-close-output! state)]
      [(key-event-up? event)
       (set-box! (BuildOutputState-scroll state)
                 (+ (unbox (BuildOutputState-scroll state)) 1))
       event-result/consume]
      [(key-event-down? event)
       (set-box! (BuildOutputState-scroll state)
                 (max 0 (- (unbox (BuildOutputState-scroll state)) 1)))
       event-result/consume]
      [(key-event-page-up? event)
       (set-box! (BuildOutputState-scroll state)
                 (+ (unbox (BuildOutputState-scroll state)) 10))
       event-result/consume]
      [(key-event-page-down? event)
       (set-box! (BuildOutputState-scroll state)
                 (max 0 (- (unbox (BuildOutputState-scroll state)) 10)))
       event-result/consume]
      [(key-event-home? event)
       (set-box! (BuildOutputState-scroll state) 1000000)
       event-result/consume]
      [(key-event-end? event)
       (set-box! (BuildOutputState-scroll state) 0)
       event-result/consume]
      [(and (char? char) (equal? char #\x) (or (not modifier) (equal? modifier 0)))
       (build-stop-process! (BuildOutputState-process state))
       event-result/consume]
      [(and (char? char) (equal? char #\q) (or (not modifier) (equal? modifier 0)))
       (build-close-output! state)]
      [(and (char? char) (equal? char #\c) (equal? modifier key-modifier-ctrl))
       (build-close-output! state)]
      [else event-result/ignore])))

;; ---------------------------------------------------------------------------
;; Quit handling

(define *quit-commands*
  '("exit" "exit!" "quit" "quit!" "write-quit" "write-quit!"
    "write-quit-all" "write-quit-all!" "quit-all" "quit-all!"
    "cquit" "cquit!"))

(define (build-editor-has-view?)
  (not (null? (filter (lambda (doc) (editor-doc-in-view? doc))
                      (editor-all-documents)))))

;; Helix has no quit event. `post-command` runs after `:q` and friends, and no
;; view left means the last one closed and the editor is exiting.
(register-hook
  'post-command
  (lambda (command)
    (when (and (member command *quit-commands*)
               (not (build-editor-has-view?)))
      (stop-all-processes!))))

;; ---------------------------------------------------------------------------
;; Entry points

;;@doc
;;Opens the build command picker.
;;
;;Commands are read from `build-add-command!`, the project's
;;`.build-commands` file, and detected build files.
(define (build-picker)
  (let ([items (build-all-commands)])
    (if (null? items)
        (set-status! "build: no commands found")
        (push-component!
          (new-component! "build-command-picker"
                          (BuildPickerState 'commands (box items) (box items)
                                            (box "") (box 0) (box #f))
                          build-picker-render
                          (hash "handle_event" build-picker-handle-event
                                "cursor" build-picker-cursor))))))

;;@doc
;;Lists background commands. Enter shows output, Ctrl-k stops a process, and
;;Ctrl-d removes a stopped process from the list.
(define (build-processes)
  (for-each drain-process! (all-processes))
  (let ([items (all-processes)])
    (if (null? items)
        (set-status! "build: no background processes")
        (push-component!
          (new-component! "build-process-picker"
                          (BuildPickerState 'processes (box items) (box items)
                                            (box "") (box 0) (box #f))
                          build-picker-render
                          (hash "handle_event" build-picker-handle-event
                                "cursor" build-picker-cursor))))))

;;@doc
;;Prompts for a shell command and runs it.
(define (build-run)
  (push-component!
    (prompt "Run command: "
            (lambda (input)
              (let ([command (trim input)])
                (when (not (string=? command ""))
                  (helix.run-shell-command (build-shell-command command))))))))
