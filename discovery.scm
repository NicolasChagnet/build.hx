;; Discovers build commands for a project directory.
;;
;; This module deliberately avoids Helix APIs so the detection logic can be
;; exercised with the Steel CLI. `main.scm` supplies the editor integration and
;; the user's own commands.

(require-builtin steel/json)

(provide discover-commands
         dedupe-commands)

(define (join root name)
  (string-append root (path-separator) name))

(define (file-in root name)
  (let ([path (join root name)])
    (and (path-exists? path) path)))

(define (read-text path)
  (when path
    (with-handler
      (lambda (_) #f)
      (read-port-to-string (open-input-file path)))))

(define (read-lines path)
  (let ([text (read-text path)])
    (if text
        (split-many text "\n")
        '())))

(define (directory-entries root)
  (with-handler
    (lambda (_) '())
    (read-dir root)))

(define (has-file-with-suffix? root suffix)
  (not (null? (filter (lambda (entry) (ends-with? entry suffix))
                      (directory-entries root)))))

(define (cmd label command [background #f])
  (list label command background))

(define background-targets '("dev" "start" "serve" "watch" "preview"))

(define (background-target? name)
  (not (not (member name background-targets))))

;; Keep the first command for each shell string so overlapping detectors do not
;; produce duplicate rows.
(define (dedupe-commands commands)
  (let loop ([remaining commands] [seen '()] [result '()])
    (cond
      [(null? remaining) (reverse result)]
      [(member (cadr (car remaining)) seen)
       (loop (cdr remaining) seen result)]
      [else
       (loop (cdr remaining)
             (cons (cadr (car remaining)) seen)
             (cons (car remaining) result))])))

(define (keep predicate items)
  (cond
    [(null? items) '()]
    [else
     (let ([value (predicate (car items))])
       (if value
           (cons value (keep predicate (cdr items)))
           (keep predicate (cdr items))))]))

;; ---------------------------------------------------------------------------
;; User commands

;; Reads `.build-commands` from the project root. Each non-comment line is
;; either `label = shell command` or just a shell command (used as its label).
(define (project-commands root)
  (let ([path (file-in root ".build-commands")])
    (if path
        (keep parse-command-line (read-lines path))
        '())))

(define (parse-command-line line)
  (let ([text (trim line)])
    (cond
      [(or (string=? text "") (starts-with? text "#")
           (starts-with? text "=") (ends-with? text "="))
       #f]
      [else
       ;; `label = command` needs spaces around `=`, so commands that contain
       ;; assignments such as `FOO=1 make` are still read as plain commands.
       (let ([parts (split-many text " = ")])
         (if (> (length parts) 1)
             (let ([label (trim (car parts))]
                   [command (trim (string-join (cdr parts) " = "))])
               (cond
                 [(string=? command "") #f]
                 [(ends-with? command "&")
                  (let ([plain (trim (substring command 0 (- (string-length command) 1)))])
                    (cmd (if (string=? label "") plain label) plain #t))]
                 [(string=? label "") (cmd command command #f)]
                 [else (cmd label command #f)]))
             (if (ends-with? text "&")
                 (let ([plain (trim (substring text 0 (- (string-length text) 1)))])
                   (cmd plain plain #t))
                 (cmd text text #f))))])))

;; ---------------------------------------------------------------------------
;; Make

(define (first-token text)
  (let ([tokens (filter (lambda (part) (not (string=? part "")))
                        (split-many (trim text) " "))])
    (if (null? tokens) #f (car tokens))))

(define (makefile-target line)
  (let ([text (trim line)])
    (cond
      [(or (string=? text "") (starts-with? text "#")) #f]
      [(or (starts-with? line " ") (starts-with? line "\t")) #f]
      [(or (starts-with? text ".") (starts-with? text "include")
           (starts-with? text "define") (starts-with? text "endef")
           (starts-with? text "ifeq") (starts-with? text "ifneq")
           (starts-with? text "ifdef") (starts-with? text "ifndef")
           (starts-with? text "else") (starts-with? text "endif")
           (starts-with? text "export") (starts-with? text "unexport")
           (starts-with? text "vpath"))
       #f]
      [(string-contains? text "=") #f]
      [else
       (let ([parts (split-many text ":")])
         (and (> (length parts) 1)
              (let ([name (first-token (car parts))])
                (and name
                     (not (string-contains? name "%"))
                     (not (string-contains? name "$"))
                     name))))])))

(define (makefile-commands path)
  (cons (cmd "make" "make")
        (map (lambda (target)
               (cmd (string-append "make " target)
                    (string-append "make " target)
                    (background-target? target)))
             (keep makefile-target (read-lines path)))))

;; ---------------------------------------------------------------------------
;; just

(define (just-recipe line)
  (let ([text (trim line)])
    (cond
      [(or (string=? text "") (starts-with? text "#") (starts-with? text "["))
       #f]
      [(or (starts-with? line " ") (starts-with? line "\t")) #f]
      [(or (starts-with? text "set ") (starts-with? text "export ")
           (starts-with? text "alias ") (starts-with? text "import ")
           (starts-with? text "mod ") (starts-with? text "assert ")
           (string-contains? text ":="))
       #f]
      [else
       (let ([parts (split-many text ":")])
         (and (> (length parts) 1)
              (let ([name (first-token (car parts))])
                (and name
                     (not (string=? name ""))
                     (not (starts-with? name "_"))
                     (not (string-contains? name "="))
                     name))))])))

(define (just-commands path)
  (cons (cmd "just" "just")
        (map (lambda (recipe)
               (cmd (string-append "just " recipe)
                    (string-append "just " recipe)
                    (background-target? recipe)))
             (keep just-recipe (read-lines path)))))

;; ---------------------------------------------------------------------------
;; JavaScript and TypeScript

(define (package-manager root)
  (cond
    [(path-exists? (join root "pnpm-lock.yaml")) "pnpm"]
    [(path-exists? (join root "yarn.lock")) "yarn"]
    [(or (path-exists? (join root "bun.lockb"))
         (path-exists? (join root "bun.lock"))) "bun"]
    [else "npm"]))

(define (package-commands path root)
  (let* ([text (read-text path)]
         [package (and text
                       (with-handler (lambda (_) #f)
                         (string->jsexpr text)))]
         [scripts (and package
                       (hash? package)
                       (with-handler (lambda (_) #f)
                         (hash-ref package 'scripts)))])
    (if (and scripts (hash? scripts))
        (let ([manager (package-manager root)])
          (map (lambda (name)
                 (cmd (string-append manager " run " name)
                      (string-append manager " run " name)
                      (background-target? name)))
               (sort (map symbol->string (hash-keys->list scripts)) string<?)))
        '())))

;; ---------------------------------------------------------------------------
;; Other project types

(define (cargo-commands)
  (list (cmd "cargo build" "cargo build")
        (cmd "cargo test" "cargo test")
        (cmd "cargo run" "cargo run")
        (cmd "cargo clippy" "cargo clippy --all-targets")
        (cmd "cargo fmt" "cargo fmt")
        (cmd "cargo doc" "cargo doc --no-deps")))

(define (dune-commands)
  (list (cmd "dune build" "dune build")
        (cmd "dune runtest" "dune runtest")
        (cmd "dune fmt" "dune fmt")))

(define (project-mentions? root name)
  (let ([text (read-text (join root "pyproject.toml"))])
    (and text (string-contains? text name))))

(define (python-commands root)
  (let ([ruff? (project-mentions? root "ruff")])
    (cond
      [(path-exists? (join root "uv.lock"))
       (append
        (list (cmd "uv sync" "uv sync")
              (cmd "uv run pytest" "uv run pytest"))
        (if ruff?
            (list (cmd "uv run ruff check ." "uv run ruff check ."))
            '()))]
      [(path-exists? (join root "pyproject.toml"))
       (append
        (list (cmd "pytest" "pytest"))
        (if ruff?
            (list (cmd "ruff check ." "ruff check ."))
            '()))]
      [else '()])))

(define (go-commands)
  (list (cmd "go build ./..." "go build ./...")
        (cmd "go test ./..." "go test ./...")
        (cmd "go vet ./..." "go vet ./...")))

(define (cmake-commands)
  (list (cmd "cmake configure" "cmake -S . -B build")
        (cmd "cmake build" "cmake --build build")
        (cmd "ctest" "ctest --test-dir build")))

(define (meson-commands)
  (list (cmd "meson setup" "meson setup build")
        (cmd "meson compile" "meson compile -C build")
        (cmd "meson test" "meson test -C build")))

(define (zig-commands)
  (list (cmd "zig build" "zig build")
        (cmd "zig build test" "zig build test")))

(define (gradle-commands root)
  (let ([gradle (if (path-exists? (join root "gradlew")) "./gradlew" "gradle")])
    (list (cmd (string-append gradle " build") (string-append gradle " build"))
          (cmd (string-append gradle " test") (string-append gradle " test")))))

(define (maven-commands)
  (list (cmd "mvn package" "mvn package")
        (cmd "mvn test" "mvn test")))

(define (swift-commands)
  (list (cmd "swift build" "swift build")
        (cmd "swift test" "swift test")))

(define (mix-commands)
  (list (cmd "mix compile" "mix compile")
        (cmd "mix test" "mix test")))

(define (haskell-commands root)
  (cond
    [(path-exists? (join root "stack.yaml"))
     (list (cmd "stack build" "stack build")
           (cmd "stack test" "stack test"))]
    [(has-file-with-suffix? root ".cabal")
     (list (cmd "cabal build" "cabal build")
           (cmd "cabal test" "cabal test"))]
    [else '()]))

(define (ruby-commands root)
  (append
    (if (path-exists? (join root "Rakefile"))
        (list (cmd "rake" "rake"))
        '())
    (if (path-exists? (join root "Gemfile"))
        (list (cmd "bundle install" "bundle install")
              (cmd "bundle exec rake" "bundle exec rake"))
        '())))

(define (nix-commands)
  (list (cmd "nix build" "nix build")
        (cmd "nix flake check" "nix flake check")))

(define (composer-commands)
  (list (cmd "composer install" "composer install")))

;; ---------------------------------------------------------------------------
;; Entry point

(define (discover-commands root)
  (let* ([makefile (or (file-in root "Makefile")
                       (file-in root "GNUmakefile"))]
         [justfile (or (file-in root "justfile")
                       (file-in root "Justfile"))]
         [package (file-in root "package.json")])
    (dedupe-commands
     (append
      (project-commands root)
      (if makefile (makefile-commands makefile) '())
      (if justfile (just-commands justfile) '())
      (if (path-exists? (join root "Cargo.toml")) (cargo-commands) '())
      (if package (package-commands package root) '())
      (if (path-exists? (join root "dune-project")) (dune-commands) '())
      (python-commands root)
      (if (path-exists? (join root "go.mod")) (go-commands) '())
      (if (path-exists? (join root "CMakeLists.txt")) (cmake-commands) '())
      (if (path-exists? (join root "meson.build")) (meson-commands) '())
      (if (or (path-exists? (join root "build.zig"))
              (path-exists? (join root "build.zig.zon")))
          (zig-commands)
          '())
      (if (or (path-exists? (join root "build.gradle"))
              (path-exists? (join root "build.gradle.kts"))
              (path-exists? (join root "gradlew")))
          (gradle-commands root)
          '())
      (if (path-exists? (join root "pom.xml")) (maven-commands) '())
      (if (path-exists? (join root "Package.swift")) (swift-commands) '())
      (if (path-exists? (join root "mix.exs")) (mix-commands) '())
      (haskell-commands root)
      (ruby-commands root)
      (if (path-exists? (join root "flake.nix")) (nix-commands) '())
      (if (path-exists? (join root "composer.json")) (composer-commands) '())))))
