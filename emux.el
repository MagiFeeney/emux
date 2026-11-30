;;; emux.el --- Emacs as the multiplexer: persistent terminal sessions  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Magi Feeney

;; Author: Magi Feeney <matrixfeeney@gmail.com>
;; Version: 0.2.1
;; Package-Requires: ((emacs "28.1"))
;; Keywords: terminals, processes, convenience
;; URL: https://github.com/MagiFeeney/emux

;; This file is not part of GNU Emacs.  License: GPL-3.0-or-later.

;;; Commentary:

;; emux = Emacs + mux.  tmux does two jobs: it keeps runs alive when the
;; terminal closes or the connection drops, and it manages windows with
;; its own keys.  emux keeps the first job and gives the second to Emacs:
;;
;;   - each session lives on a private tmux server (`tmux -L emux') with
;;     no prefix key, no status line and no mouse, so every key you type
;;     goes to the shell;
;;   - each session is an Emacs buffer in your terminal of choice
;;     (ghostel, vterm, eat or term; see `emux-terminal'), shown in the
;;     window you are in;
;;   - quitting Emacs or losing the SSH connection only detaches: the
;;     shell and whatever runs in it keep going.
;;
;; The everyday loop:
;;
;;   M-x emux-restore  a session of this host, in this window.  With
;;                     several, pick one: the one used last is the
;;                     default (RET takes it), a new name starts one.
;;                     Shown again if it was in the background,
;;                     otherwise reattach.
;;   C-g               (in the session) back to what the window showed
;;                     before; the session keeps running
;;   C-c C-k           (in the session) end it; so do `exit' and C-d
;;
;; Other available functions:
;;
;;   emux-new         new session here (C-u: name it)
;;   emux-run         run a command in a new session
;;   emux-switch      any session on any host; a new name creates one
;;   emux-list        every session: what runs, last output, directory
;;   emux-scrollback  a session's whole history in a buffer
;;

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'files-x)
(require 'tab-bar)
(require 'tabulated-list)
(require 'ansi-color)

;; Bound with `let' around other packages' code, so they must be special.
(defvar vterm-shell)
(defvar vterm-tramp-shells)
(defvar vterm-kill-buffer-on-exit)
(defvar ghostel-kill-buffer-on-exit)
(defvar eat-kill-buffer-on-exit)
;; Read to tell a terminal's own modes (copy, char ...) apart.
(defvar vterm-copy-mode)
(defvar ghostel-semi-char-mode-map)
(defvar ghostel-char-mode-map)
(defvar eat--semi-char-mode)
(defvar eat--char-mode)
(defvar term-raw-map)
(defvar savehist-additional-variables)
(defvar termose-mode-map)
(defvar termose-history)
(defvar termose--target)
(declare-function vterm-mode "ext:vterm")
(declare-function ghostel-exec "ext:ghostel" (buffer program &optional args identity))
(declare-function eat-mode "ext:eat")
(declare-function eat-exec "ext:eat" (buffer name command startfile switches))
(declare-function term-mode "term")
(declare-function term-exec "term" (buffer name command startfile switches))
(declare-function term-char-mode "term")
(declare-function tramp-dissect-file-name "tramp" (name &optional nodefault))
(declare-function tramp-file-name-method "tramp")
(declare-function tramp-file-name-user "tramp")
(declare-function tramp-file-name-host "tramp")
(declare-function tramp-file-name-port "tramp")
(declare-function tramp-file-name-hop "tramp")
(declare-function transient-append-suffix "transient" (prefix loc suffix &optional keep-if))
(declare-function termose--text "ext:termose")
(declare-function termose--composer "ext:termose")
(declare-function termose-expand "ext:termose" (string &optional ask))
(declare-function termose-cancel "ext:termose")

;;;; User options

(defgroup emux nil
  "Persistent terminal sessions, managed by Emacs."
  :group 'terminals
  :prefix "emux-")

(defcustom emux-terminal 'auto
  "Terminal emulator for session buffers.
One of `ghostel', `vterm', `eat' and `term', or `auto' for the first of
them that is installed (`term' is built in, and reaches remote hosts
with plain ssh).  Any other terminal works through a function: it gets
a buffer and a shell script, must start a terminal running the script
in that buffer (its `default-directory' says on which host) and return
the terminal's process."
  :type '(choice (const auto) (const ghostel) (const vterm) (const eat) (const term)
                 (function :tag "Function")))

(defcustom emux-display 'same
  "Where a session's buffer is shown.
`same' uses the selected window, `window' another one, `tab' a tab
named after the session.  Anything else is used as a `display-buffer'
action."
  :type '(choice (const same) (const window) (const tab) (sexp :tag "Action")))

(defcustom emux-tab-group nil
  "Tab group of session tabs (with `emux-display' set to `tab'), or nil."
  :type '(choice (const nil) string))

(defcustom emux-hints t
  "Non-nil means the first session shown says which keys hide and end it."
  :type 'boolean)

(defcustom emux-tmux-program "tmux"
  "The tmux executable.
Set it per host with connection-local variables if it differs."
  :type 'string)

(defcustom emux-socket "emux"
  "Name of the private tmux server (`tmux -L NAME').
It never touches your own tmux sessions."
  :type 'string)

(defcustom emux-tmux-options
  '(("prefix" . "None") ("prefix2" . "None") ("status" . "off") ("mouse" . "off")
    ("escape-time" . "10") ("history-limit" . "50000") ("window-size" . "latest")
    ("allow-passthrough" . "on")
    ("terminal-overrides" . "*:smcup@:rmcup@,xterm-256color:Tc"))
  "Options set on the emux tmux server.
The defaults leave tmux no keys and no status line, keep 50000 lines of
history, let the Emacs terminal keep its own scrollback (smcup@) and
pass shell-integration escapes (directory tracking) through.  Options
the installed tmux doesn't know are ignored."
  :type '(alist :key-type string :value-type string))

(defcustom emux-remote-hosts nil
  "Remote hosts to look for sessions on, as TRAMP prefixes like \"/ssh:gpu1:\".
Hosts you open sessions on are remembered too (with `savehist-mode')."
  :type '(repeat string))

(defcustom emux-unset-environment
  '("INSIDE_EMACS" "LC_ALL" "TMOUT" "PAGER" "ENV" "PS1" "PS2" "PS3"
    "PROMPT_COMMAND" "HISTFILE" "HISTFILESIZE" "HISTSIZE")
  "Variables dropped from the environment of sessions on remote hosts.
The tmux server there is started from TRAMP's shell, which sets these
\(PAGER=cat, no history, its own prompt ...).  Login shells in the
sessions set them again the usual way."
  :type '(repeat string))

(defcustom emux-name-skip
  '("uv" "run" "python" "python3" "srun" "sbatch" "salloc" "time" "nohup" "env"
    "sudo" "exec" "bash" "sh" "zsh" "conda" "poetry" "pipenv" "accelerate"
    "launch" "torchrun" "deepspeed" "nice" "watch")
  "Words skipped when naming a session after its command."
  :type '(repeat string))

;;;; State

(defvar emux--known-hosts nil
  "Remote hosts (TRAMP prefixes) sessions were opened on.")
(defvar emux--recent nil
  "Sessions as (HOST . NAME), the most recently shown first.")
(with-eval-after-load 'savehist
  (add-to-list 'savehist-additional-variables 'emux--known-hosts)
  (add-to-list 'savehist-additional-variables 'emux--recent))
(defvar emux--hinted nil "Non-nil once the keys were shown.")

(defvar-local emux--session nil "(HOST . NAME) of the session in this buffer.")
(put 'emux--session 'permanent-local t)
(defvar-local emux--process nil "Terminal process attached to the session.")
(put 'emux--process 'permanent-local t)
(defvar-local emux--exit nil "How the last terminal process ended.")

(defconst emux--shells
  '("bash" "zsh" "fish" "sh" "dash" "ksh" "mksh" "tcsh" "csh" "nu" "xonsh"
    "elvish" "login")
  "Foreground commands meaning the shell is idle at its prompt.")

(defconst emux--format
  (string-join '("#{session_name}" "#{window_active}#{pane_active}"
                 "#{session_attached}" "#{window_activity}" "#{session_last_attached}"
                 "#{pane_current_command}" "#{pane_current_path}")
               "\t")
  "Fields read by `emux--sessions'; the path stays last.")

;;;; Talking to tmux

(defun emux--sq (s)
  "Quote S for a POSIX shell."
  (concat "'" (replace-regexp-in-string "'" "'\\''" s t t) "'"))

(defun emux--arg (s)
  "Protect S from tmux's command parser: a trailing `;' would end a command."
  (if (string-suffix-p ";" s) (concat (substring s 0 -1) "\\;") s))

(defun emux--home (host)
  "Home directory on HOST (nil: this machine)."
  (if host (concat host "~/") (expand-file-name "~/")))

(defun emux--host-label (host)
  "Short name of HOST."
  (if host (file-remote-p host 'host) "local"))

(defun emux--label (host name)
  "Session NAME, with @HOST when remote."
  (if host (concat name "@" (file-remote-p host 'host)) name))

(defun emux--call (host commands)
  "Run tmux COMMANDS on HOST and return (STATUS . OUTPUT).
COMMANDS is a list of argument lists, run in sequence by one tmux call.
STATUS is 127 when HOST has no tmux."
  (let ((default-directory (emux--home host))
        (process-environment (cons "TMUX" process-environment))) ; unset
    (with-temp-buffer
      (cons (condition-case err
                (apply #'process-file
                       (with-connection-local-variables emux-tmux-program)
                       nil t nil "-L" emux-socket "-f" "/dev/null" "-u"
                       (cdr (cl-loop for c in commands
                                     append (cons ";" (mapcar #'emux--arg c)))))
              ;; A missing local program signals; a remote one returns 127.
              (file-missing (insert (error-message-string err)) 127))
            (buffer-string)))))

(defun emux--tmux (host &rest commands)
  "Run tmux COMMANDS on HOST, return the output, signal tmux's error."
  (pcase-let ((`(,status . ,out) (emux--call host commands)))
    (cond ((eq status 0) out)
          ((eq status 127)
           (user-error "emux: no tmux on %s (see `emux-tmux-program')"
                       (emux--host-label host)))
          (t (user-error "emux: %s" (string-trim out))))))

(defun emux--sessions (host)
  "Sessions on HOST as plists; nil when there are none or no tmux."
  (pcase-let ((`(,status . ,out)
               (emux--call host `(("list-panes" "-a" "-F" ,emux--format)))))
    (when (eq status 0)
      (cl-loop for line in (split-string out "\n" t)
               for f = (split-string line "\t")
               when (and (nthcdr 6 f) (equal (nth 1 f) "11"))
               collect (list :host host :name (nth 0 f)
                             :attached (string-to-number (nth 2 f))
                             :activity (string-to-number (nth 3 f))
                             :seen (string-to-number (nth 4 f))
                             :command (nth 5 f)
                             :path (string-join (nthcdr 6 f) "\t"))))))

(defun emux--exists-p (host name)
  "Non-nil if session NAME exists on HOST."
  (eq 0 (car (emux--call host `(("has-session" "-t" ,(concat "=" name)))))))

(defun emux--busy (s)
  "Command running in session S, or nil when its shell is at the prompt."
  (let ((cmd (string-remove-prefix "-" (or (plist-get s :command) ""))))
    (unless (or (string-empty-p cmd) (member cmd emux--shells)) cmd)))

(defun emux--terminal ()
  "The terminal to use: a symbol, or a function (see `emux-terminal')."
  (if (not (eq emux-terminal 'auto))
      emux-terminal
    (intern (or (seq-find #'locate-library '("ghostel" "vterm" "eat")) "term"))))

(defun emux--setup (host)
  "Return the tmux commands that prepare the server on HOST for a session."
  (let ((term (emux--terminal)))
    `(("start-server")
      ,@(and host (mapcar (lambda (v) (list "set-environment" "-gu" v))
                          emux-unset-environment))
      ("set-environment" "-g" "INSIDE_EMACS"
       ,(if (memq term '(ghostel vterm eat term)) (symbol-name term) "emux"))
      ,@(mapcar (lambda (o) (list "set-option" "-gq" (car o) (cdr o)))
                emux-tmux-options))))

(defun emux--keys (name text)
  "Return tmux commands that type TEXT into session NAME, RET after each line."
  (let ((target (concat "=" name ":")))
    (cl-loop for line in (split-string (string-trim-right text "\n+") "\n")
             unless (string-empty-p line)
             collect (list "send-keys" "-t" target "-l" "--" line)
             collect (list "send-keys" "-t" target "Enter"))))

(defun emux--create (host name dir &optional command)
  "Create session NAME on HOST, starting in DIR, and type COMMAND into it."
  (apply #'emux--tmux host
         `(,@(emux--setup host)
           ("new-session" "-d" "-s" ,name
            "-c" ,(file-local-name (expand-file-name dir))
            "-x" ,(number-to-string (max 20 (frame-width)))
            "-y" ,(number-to-string (max 5 (- (frame-height) 2))))
           ,@(and command (emux--keys name command)))))

;;;; Names and order

(defun emux--clean-name (s)
  "S as a session name tmux accepts."
  (let ((n (string-trim (replace-regexp-in-string "[^[:alnum:]_-]+" "-" s) "-+" "-+")))
    (if (string-empty-p n) "main" n)))

(defun emux--dir-name (dir)
  "Last component of DIR."
  (file-name-nondirectory (directory-file-name (file-local-name dir))))

(defun emux--command-name (command)
  "A short name for COMMAND: its script, else its first meaningful word."
  (if (string-match "\\([^ \t/'\"]+\\)\\.\\(?:py\\|sh\\|jl\\|R\\|js\\|ts\\|rb\\|pl\\|lua\\)\\_>"
                    command)
      (match-string 1 command)
    (seq-find (lambda (w) (not (or (string-match-p "\\`-\\|=\\|\\`[0-9.]+\\'" w)
                                   (member w emux-name-skip))))
              (mapcar #'file-name-nondirectory
                      (split-string command "[ \t\n;|&()<>]+" t)))))

(defun emux--free-name (host base)
  "BASE, or BASE-2, BASE-3 ..., whichever is free on HOST."
  (let ((base (emux--clean-name base))
        (taken (mapcar (lambda (s) (plist-get s :name)) (emux--sessions host))))
    (cl-loop for i from 1
             for n = (if (= i 1) base (format "%s-%d" base i))
             unless (member n taken) return n)))

(defun emux--note (host name)
  "Remember session NAME on HOST as the one used last."
  (let ((key (cons host name)))
    (setq emux--recent (seq-take (cons key (delete key emux--recent)) 100))))

(defun emux--by-recency (sessions)
  "SESSIONS, the one shown last in Emacs first, then by last attach and output."
  (let ((key (lambda (s)
               (list (or (cl-position (cons (plist-get s :host) (plist-get s :name))
                                      emux--recent :test #'equal)
                         most-positive-fixnum)
                     (- (plist-get s :seen))
                     (- (plist-get s :activity))))))
    (sort (copy-sequence sessions)
          (lambda (a b)
            (cl-loop for x in (funcall key a) for y in (funcall key b)
                     unless (= x y) return (< x y))))))

;;;; Terminal buffers

(defun emux--attach-script (name)
  "Shell code that attaches to session NAME, whatever TERM the terminal set."
  (format (concat "unset TMUX; case \"$TERM\" in ''|dumb) TERM=xterm-256color;; esac; "
                  "infocmp \"$TERM\" >/dev/null 2>&1 || TERM=xterm-256color; export TERM; "
                  "exec %s -L %s -u attach-session -t %s")
          (emux--sq (with-connection-local-variables emux-tmux-program))
          (emux--sq emux-socket) (emux--sq (concat "=" name))))

(defun emux--term (buf script)
  "Run SCRIPT in `term' buffer BUF; remote hosts are reached with ssh."
  (require 'term)
  (with-current-buffer buf
    (let* ((v (and (file-remote-p default-directory)
                   (tramp-dissect-file-name default-directory)))
           (default-directory (expand-file-name "~/"))) ; term runs locally
      (term-mode)
      (cond
       ((not v) (term-exec buf (buffer-name) "sh" nil (list "-c" script)))
       ((or (tramp-file-name-hop v)
            (not (member (tramp-file-name-method v) '("ssh" "sshx" "scp" "scpx" "rsync"))))
        (user-error "emux: `term' reaches remote sessions only over plain ssh; use vterm or eat"))
       (t (term-exec buf (buffer-name) "ssh" nil
                     `(,@(and (tramp-file-name-port v) (list "-p" (tramp-file-name-port v)))
                       "-t" ,(if (tramp-file-name-user v)
                                 (concat (tramp-file-name-user v) "@" (tramp-file-name-host v))
                               (tramp-file-name-host v))
                       ,(concat "sh -c " (emux--sq script))))))
      (term-char-mode))))

(defun emux--start-terminal (buf script)
  "Start the terminal in BUF running shell SCRIPT; return its process."
  (with-current-buffer buf
    (let ((term (emux--terminal)))
      (pcase term
        ('ghostel
         (require 'ghostel)
         (unless (fboundp 'ghostel-exec)
           (user-error "emux: this ghostel has no `ghostel-exec'; update it"))
         (ghostel-exec buf "sh" (list "-c" script)))
        ('vterm
         (require 'vterm)
         (let* ((cmd (concat "sh -c " (emux--sq script)))
                (method (file-remote-p default-directory 'method))
                (vterm-shell cmd)
                (vterm-tramp-shells (if method `((,method ,cmd)) vterm-tramp-shells)))
           (vterm-mode)
           (get-buffer-process buf)))
        ('eat
         (require 'eat)
         (let ((eat-kill-buffer-on-exit nil))
           (eat-mode)
           (eat-exec buf (buffer-name) "sh" nil (list "-c" script))
           (get-buffer-process buf)))
        ('term
         (emux--term buf script)
         (get-buffer-process buf))
        (_ (funcall term buf script))))))

(defun emux--attach (buf)
  "Start BUF's terminal, attached to its session."
  (with-current-buffer buf
    (let ((session emux--session)
          (dir default-directory)
          proc)
      (emux--dead-mode -1)
      (let ((inhibit-read-only t)) (erase-buffer))
      ;; Start from home: the session's directory may be gone.
      (setq default-directory (emux--home (car session)))
      (unwind-protect
          (setq proc (emux--start-terminal buf (emux--attach-script (cdr session))))
        (setq default-directory dir))
      (setq emux--session session
            emux--process proc)
      (set-process-query-on-exit-flag proc nil)
      (add-function :around (process-sentinel proc) #'emux--sentinel)
      (add-hook 'kill-buffer-hook #'emux--close-tabs nil t)
      (emux-session-mode 1)
      proc)))

(defun emux--sentinel (orig proc event)
  "Run the terminal's own sentinel ORIG for PROC and EVENT, then act.
A clean exit means the session ended or was killed: the buffer goes.
Anything else (lost connection, killed client) keeps the buffer, so
RET can reattach."
  (let ((vterm-kill-buffer-on-exit nil)
        (ghostel-kill-buffer-on-exit nil)
        (eat-kill-buffer-on-exit nil))
    (unless (eq orig 'internal-default-process-sentinel)
      (with-demoted-errors "emux: %S" (funcall orig proc event))))
  (let ((buf (process-buffer proc)))
    (when (and (buffer-live-p buf)
               (not (process-live-p proc))
               (eq proc (buffer-local-value 'emux--process buf)))
      ;; ghostel's native PTY reports the child's status on the process.
      (if (eq 0 (or (process-get proc 'ghostel--exit-status)
                    (and (string-prefix-p "finished" event) 0)))
          (kill-buffer buf)
        (with-current-buffer buf
          (setq emux--exit (string-trim event))
          (emux--dead-mode 1))))))

;;;; Keys in session buffers

(defun emux--raw-p ()
  "Non-nil when the terminal takes every key itself (its char mode)."
  (or (and (boundp 'ghostel-char-mode-map) (eq (current-local-map) ghostel-char-mode-map))
      (bound-and-true-p eat--char-mode)))

(defun emux--typing-p ()
  "Non-nil when keys go to the shell: no region, copy, line or Emacs mode."
  (not (or (region-active-p)
           (emux--raw-p)
           (bound-and-true-p vterm-copy-mode)
           (and (derived-mode-p 'ghostel-mode)
                (not (eq (current-local-map) (bound-and-true-p ghostel-semi-char-mode-map))))
           (and (derived-mode-p 'eat-mode) (not (bound-and-true-p eat--semi-char-mode)))
           (and (derived-mode-p 'term-mode)          ; line mode
                (not (eq (current-local-map) (bound-and-true-p term-raw-map)))))))

(defvar emux-session-mode-map
  (let ((m (make-sparse-keymap))
        (c (make-sparse-keymap)))
    (define-key c (kbd "C-k") #'emux-kill)
    ;; Filters step aside for the terminal's own modes: C-g leaves copy
    ;; mode there, and char mode gets C-c as typed.
    (define-key m (kbd "C-c")
                `(menu-item "" ,c :filter ,(lambda (b) (unless (emux--raw-p) b))))
    (define-key m (kbd "C-g")
                `(menu-item "" emux-hide :filter ,(lambda (b) (when (emux--typing-p) b))))
    m)
  "Keys of session buffers, above the terminal's own.")

(define-minor-mode emux-session-mode
  "Keys of a session buffer.
\\<emux-session-mode-map>\\[emux-hide] puts the session in the background, \\[emux-kill] ends it."
  :keymap nil)

(defvar emux--dead-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m "q" #'kill-current-buffer)
    (define-key m "g" #'emux-reattach)
    (define-key m (kbd "RET") #'emux-reattach) ; last defined, first shown
    m)
  "Keys of a session buffer whose terminal has gone.")

(define-minor-mode emux--dead-mode
  "Session buffer whose terminal process has gone."
  :lighter " emux:off"
  (if emux--dead-mode
      (setq-local header-line-format
                  (format (substitute-command-keys
                           " emux: disconnected (%s)  \\<emux--dead-mode-map>\
\\[emux-reattach] reattach   \\[kill-current-buffer] close")
                          (or emux--exit "process ended")))
    (kill-local-variable 'header-line-format)))

;; Above every other keymap: the terminals' own modes bind these keys too.
(add-to-list 'emulation-mode-map-alists
             `((emux--dead-mode . ,emux--dead-mode-map)
               (emux-session-mode . ,emux-session-mode-map)))

;;;; Showing buffers

(defun emux--buffers ()
  "Buffers showing sessions."
  (seq-filter (lambda (b) (buffer-local-value 'emux--session b)) (buffer-list)))

(defun emux--buffer (host name)
  "The buffer showing session NAME on HOST, if any."
  (seq-find (lambda (b) (equal (buffer-local-value 'emux--session b) (cons host name)))
            (buffer-list)))

(defun emux--display-in-tab (buffer alist)
  "Like `display-buffer-in-tab' for BUFFER and ALIST, reusing a stale tab."
  (or (display-buffer-in-tab buffer alist)
      (and (equal (alist-get 'name (assq 'current-tab (funcall tab-bar-tabs-function)))
                  (alist-get 'tab-name alist))
           (display-buffer-same-window buffer alist))))

(defun emux--show (buf)
  "Show and select BUF according to `emux-display'."
  (pcase-let ((`(,host . ,name) (buffer-local-value 'emux--session buf)))
    (emux--note host name)
    (pop-to-buffer
     buf (pcase emux-display
           ('same '((display-buffer-reuse-window display-buffer-same-window)))
           ('window nil)
           ('tab `((emux--display-in-tab)
                   (tab-name . ,(emux--label host name))
                   ,@(and emux-tab-group `((tab-group . ,emux-tab-group)))
                   (reusable-frames . t)))
           (action action)))))

(defun emux--close-tabs ()
  "Close the tabs named after this buffer's session that show nothing else."
  (when (and emux--session (eq emux-display 'tab))
    (let ((buf (current-buffer))
          (name (emux--label (car emux--session) (cdr emux--session))))
      (dolist (frame (frame-list))
        (with-selected-frame frame
          (let ((tabs (funcall tab-bar-tabs-function)))
            (cl-loop
             for i downfrom (1- (length tabs)) to 0
             for tab = (nth i tabs)
             when (and (cdr (funcall tab-bar-tabs-function))
                       (equal (alist-get 'name tab) name)
                       (if (eq (car tab) 'current-tab)
                           (let ((w (frame-root-window)))
                             (and (window-live-p w) (eq (window-buffer w) buf)))
                         (equal (mapcar (lambda (b) (if (bufferp b) (buffer-name b) b))
                                        (window-state-buffers (alist-get 'ws tab)))
                                (list (buffer-name buf)))))
             do (tab-bar-close-tab (1+ i)))))))))

(defun emux--open (host name &optional no-display dir)
  "Show session NAME on HOST in its buffer, attaching it if needed.
A buffer that is still around is reused.  With NO-DISPLAY only make the
buffer.  DIR becomes its `default-directory'.  Return the buffer."
  (when host (add-to-list 'emux--known-hosts host))
  (let ((buf (emux--buffer host name)))
    (if buf
        (progn
          (unless no-display (emux--show buf))
          (unless (process-live-p (buffer-local-value 'emux--process buf))
            (with-current-buffer buf (emux-reattach))))
      (setq buf (generate-new-buffer (format "*emux: %s*" (emux--label host name))))
      (with-current-buffer buf
        (setq default-directory (file-name-as-directory (or dir (emux--home host)))
              emux--session (cons host name)))
      ;; Shown before the terminal starts, so it starts at the right size.
      (unless no-display (emux--show buf))
      (emux--attach buf))
    buf))

(defun emux--announce (buf)
  "Name the session in BUF, and the first time, its keys."
  (when (buffer-live-p buf)
    (pcase-let ((`(,host . ,name) (buffer-local-value 'emux--session buf)))
      (message "emux: %s%s" (emux--label host name)
               (if (or emux--hinted (not emux-hints)) ""
                 (setq emux--hinted t)
                 ;; In BUF, where the keys' filters let them through.
                 (with-current-buffer buf
                   (substitute-command-keys "  ·  \\<emux-session-mode-map>\
\\[emux-hide] puts it in the background, \\[emux-kill] ends it")))))))

;;;; Commands

;;;###autoload
(defun emux-restore (&optional all)
  "Show a session of this host in this window.
This host is the one `default-directory' is on; with no session there,
the sessions on connected hosts count.  One session is shown right
away.  With several, pick one: the one used last is the default, and a
new name starts a session here.  A buffer still around (put in the
background with \\<emux-session-mode-map>\\[emux-hide]) comes back as it was; \
otherwise the session is
reattached.  With no session at all, offer to start one here.  With
prefix ALL, choose among every host's sessions (see `emux-switch')."
  (interactive "P")
  (if all
      (emux-switch)
    (let* ((here (file-remote-p default-directory))
           (pool (or (emux--sessions here) (emux--all-sessions)))
           (pick (if (cdr pool)
                     (emux--complete "Session or new name" pool)
                   (car pool))))
      (cond
       ((stringp pick) (emux-new pick nil t))
       (pick (emux--announce (emux--open (plist-get pick :host) (plist-get pick :name))))
       ((y-or-n-p (format "No emux session on %s; start one in %s? "
                          (emux--host-label here) (abbreviate-file-name default-directory)))
        (emux-new nil nil t))))))

(defun emux-hide ()
  "Put this session in the background, giving the window back what it had.
The session keeps running and its buffer stays, so \\[emux-restore]
brings it back at once."
  (interactive)
  (let ((buf (current-buffer)))
    (unless emux--session (user-error "Not an emux buffer"))
    (if (and (eq emux-display 'tab)
             (one-window-p t)
             (cdr (funcall tab-bar-tabs-function))
             (equal (alist-get 'name (assq 'current-tab (funcall tab-bar-tabs-function)))
                    (emux--label (car emux--session) (cdr emux--session))))
        (progn (bury-buffer buf) (tab-bar-close-tab))
      (quit-window nil (if (eq (window-buffer) buf) (selected-window) (get-buffer-window buf))))))

(defun emux-reattach ()
  "Connect this buffer to its session again."
  (interactive)
  (pcase-let ((`(,host . ,name) (or emux--session (user-error "Not an emux buffer"))))
    (cond ((process-live-p emux--process) (message "Already attached"))
          ((emux--exists-p host name) (emux--attach (current-buffer)))
          (t (message "emux: session %s is gone" (emux--label host name))
             (kill-buffer)))))

;;;###autoload
(defun emux-new (&optional name dir display)
  "Open a new persistent session in DIR (default: this buffer's directory).
Interactively, show it; with a prefix argument, ask for its NAME.  An
existing NAME is attached instead.  Return the buffer, made current
when not displayed, so `termose-new-terminal' can call this."
  (interactive (list (and current-prefix-arg (read-string "Session name: ")) nil t))
  (let* ((dir (or dir default-directory))
         (host (file-remote-p dir))
         (given name)
         (name (if name (emux--clean-name name)
                 (emux--free-name host (emux--dir-name dir)))))
    (unless (and given (emux--exists-p host name))
      (emux--create host name dir))
    (let ((buf (emux--open host name (not display) dir)))
      (if display (emux--announce buf) (set-buffer buf))
      buf)))

;;;###autoload
(defun emux-run (command &optional name dir)
  "Run COMMAND in a new persistent session started in DIR.
COMMAND is typed into the session's shell, so it lands in history and
the shell stays when it ends.  The session is named after the script
COMMAND runs; with a prefix argument, ask for the NAME.  Return the buffer."
  (interactive (list (read-shell-command "Run persistently: ")
                     (and current-prefix-arg (read-string "Session name: "))))
  (let* ((dir (or dir default-directory))
         (host (file-remote-p dir))
         (name (if name (emux--clean-name name)
                 (emux--free-name host (or (emux--command-name command)
                                           (emux--dir-name dir))))))
    (emux--create host name dir command)
    (let ((buf (emux--open host name nil dir)))
      (emux--announce buf)
      buf)))

(defun emux--hosts (&optional all)
  "Return the hosts to search for sessions.
That is this machine, the current host, hosts with session buffers, and
remembered hosts that are connected (with ALL, every one)."
  (delete-dups
   (append (list nil (file-remote-p default-directory))
           (mapcar (lambda (b) (car (buffer-local-value 'emux--session b))) (emux--buffers))
           (seq-filter (lambda (h) (or all (file-remote-p h nil t)))
                       (append emux-remote-hosts emux--known-hosts)))))

(defun emux--all-sessions (&optional all)
  "Sessions on `emux--hosts' (ALL is passed on)."
  (cl-loop for host in (emux--hosts all)
           append (condition-case err (emux--sessions host)
                    (error (message "emux: %s: %s" (emux--host-label host)
                                    (error-message-string err))
                           nil))))

(defun emux--ago (time)
  "How long ago TIME (seconds since the epoch) was, briefly."
  (if (not (and time (> time 0))) ""
    (let ((s (max 0 (truncate (- (float-time) time)))))
      (cond ((< s 60) (format "%ds" s))
            ((< s 3600) (format "%dm" (/ s 60)))
            ((< s 86400) (format "%dh" (/ s 3600)))
            (t (format "%dd" (/ s 86400)))))))

(defun emux--annotation (s)
  "Completion annotation for session S."
  (when s
    (let ((busy (emux--busy s)))
      (concat (propertize " " 'display '(space :align-to 28))
              (propertize (or busy "idle") 'face (if busy 'success 'shadow))
              "  " (propertize (emux--ago (plist-get s :activity)) 'face 'shadow)
              "  " (propertize (abbreviate-file-name (plist-get s :path))
                               'face 'completions-annotations)))))

(defun emux--complete (prompt sessions &optional require-match)
  "Read one of SESSIONS; PROMPT is bare, like \"Session\".
The one used last comes first and is the default.  Return its plist,
the text typed if it names no session, or nil for no input.
REQUIRE-MATCH is passed to `completing-read'."
  (let* ((table (mapcar (lambda (s) (cons (emux--label (plist-get s :host) (plist-get s :name)) s))
                        (emux--by-recency sessions)))
         (default (caar table))
         (pick (completing-read
                (format-prompt prompt default)
                (lambda (str pred action)
                  (if (eq action 'metadata)
                      `(metadata (category . emux-session)
                                 (display-sort-function . identity)
                                 (annotation-function
                                  . ,(lambda (c) (emux--annotation (cdr (assoc c table))))))
                    (complete-with-action action table str pred)))
                nil require-match nil nil default)))
    (cond ((assoc pick table) (cdr (assoc pick table)))
          ((not (string-empty-p pick)) pick))))

(defun emux--read-session (prompt)
  "The session at point or of this buffer, else one read with PROMPT.
Return (HOST . NAME)."
  (or (and (derived-mode-p 'emux-list-mode) (tabulated-list-get-id))
      emux--session
      (let ((s (emux--complete prompt (or (emux--all-sessions) (user-error "No sessions")) t)))
        (cons (plist-get s :host) (plist-get s :name)))))

;;;###autoload
(defun emux-switch (&optional all)
  "Show a session, attaching it if needed; the last used come first.
A name that matches no session creates one in this directory.  With
prefix ALL, also look on every remembered host."
  (interactive "P")
  (let ((pick (emux--complete "Session or new name" (emux--all-sessions all))))
    (cond ((null pick) (user-error "No session chosen"))
          ((stringp pick) (emux-new pick nil t))
          (t (emux--announce (emux--open (plist-get pick :host) (plist-get pick :name)))))))

(defun emux-kill (session)
  "Kill SESSION, (HOST . NAME), and everything running in it."
  (interactive (list (emux--read-session "Kill session")))
  (pcase-let* ((`(,host . ,name) session)
               (busy (emux--busy (seq-find (lambda (s) (equal (plist-get s :name) name))
                                           (emux--sessions host))))
               (label (emux--label host name)))
    (when (if busy
              (yes-or-no-p (format "Kill %s, still running %s? " label busy))
            (y-or-n-p (format "Kill session %s? " label)))
      (emux--tmux host `("kill-session" "-t" ,(concat "=" name)))
      (setq emux--recent (delete (cons host name) emux--recent))
      (emux--refresh-list))))

(defun emux-detach (session)
  "Close the buffer of SESSION, (HOST . NAME), leaving the session running.
Unlike \\<emux-session-mode-map>\\[emux-hide], this also disconnects it from Emacs."
  (interactive (list (emux--read-session "Detach session")))
  (let ((buf (emux--buffer (car session) (cdr session))))
    (if buf (kill-buffer buf) (message "%s is not open in Emacs" (cdr session)))
    (emux--refresh-list)))

(defun emux-rename (session new)
  "Rename SESSION, (HOST . NAME), to NEW, along with its buffer and tab."
  (interactive (let ((s (emux--read-session "Rename session")))
                 (list s (read-string (format "Rename %s to: " (cdr s)) (cdr s)))))
  (pcase-let ((`(,host . ,name) session)
              (new (emux--clean-name new)))
    (emux--tmux host `("rename-session" "-t" ,(concat "=" name) ,new))
    (setq emux--recent (mapcar (lambda (k) (if (equal k session) (cons host new) k))
                               emux--recent))
    (when-let* ((buf (emux--buffer host name)))
      (with-current-buffer buf
        (setq emux--session (cons host new))
        (rename-buffer (format "*emux: %s*" (emux--label host new)) t))
      (ignore-errors
        (tab-bar-rename-tab-by-name (emux--label host name) (emux--label host new))))
    (emux--refresh-list)))

(defun emux-send (session command)
  "Type COMMAND into the shell of SESSION, (HOST . NAME), and press RET.
Works whether or not the session is open in Emacs."
  (interactive (let ((s (emux--read-session "Send to session")))
                 (list s (read-shell-command (format "Send to %s: " (cdr s))))))
  (apply #'emux--tmux (car session) (emux--keys (cdr session) command)))

(defun emux-interrupt (session)
  "Interrupt the command running in SESSION, (HOST . NAME), without opening it.
Like typing Control-C in its shell."
  (interactive (list (emux--read-session "Interrupt session")))
  (emux--tmux (car session) `("send-keys" "-t" ,(concat "=" (cdr session) ":") "C-c")))

(defun emux-scrollback (session)
  "Show the whole history of SESSION, (HOST . NAME), in a buffer.
tmux keeps the last history-limit lines (see `emux-tmux-options'),
also of output produced while nothing was attached."
  (interactive (list (emux--read-session "History of session")))
  (pcase-let* ((`(,host . ,name) session)
               (text (emux--tmux host `("capture-pane" "-p" "-e" "-J" "-S" "-" "-E" "-"
                                        "-t" ,(concat "=" name ":"))))
               (buf (get-buffer-create (format "*emux history: %s*" (emux--label host name)))))
    (with-current-buffer buf
      (special-mode)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (ansi-color-apply-on-region (point-min) (point-max))
        (delete-trailing-whitespace))
      (setq default-directory (emux--home host)))
    (pop-to-buffer buf)
    (goto-char (point-max))
    (recenter -1)))

;;;; Session list

(defvar-local emux--list-all nil "Whether the list covers every remembered host.")

(defun emux--refresh-list ()
  "Refresh the session list if it is shown."
  (when-let* ((buf (get-buffer "*emux*")))
    (when (get-buffer-window buf t)
      (with-current-buffer buf (revert-buffer)))))

(defun emux--list-entries ()
  "Entries for `tabulated-list-entries'."
  (setq tabulated-list-entries
        (mapcar
         (lambda (s)
           (let* ((host (plist-get s :host))
                  (name (plist-get s :name))
                  (busy (emux--busy s)))
             (list (cons host name)
                   (vector (cond ((emux--buffer host name) "●")
                                 ((> (plist-get s :attached) 0) "○")
                                 (t " "))
                           name
                           (emux--host-label host)
                           (if busy (propertize busy 'face 'success)
                             (propertize "idle" 'face 'shadow))
                           (emux--ago (plist-get s :activity))
                           (abbreviate-file-name (plist-get s :path))))))
         (emux--all-sessions emux--list-all))))

(defvar emux-list-mode-map
  (let ((m (make-sparse-keymap)))
    (set-keymap-parent m tabulated-list-mode-map)
    (define-key m (kbd "RET") #'emux-list-open)
    (define-key m "o" #'emux-list-open-other-window)
    (define-key m "s" #'emux-send)
    (define-key m "i" #'emux-interrupt)
    (define-key m "h" #'emux-scrollback)
    (define-key m "r" #'emux-rename)
    (define-key m "d" #'emux-detach)
    (define-key m "k" #'emux-kill)
    m)
  "Keymap of `emux-list-mode'.")

(define-derived-mode emux-list-mode tabulated-list-mode "emux"
  "Sessions on this machine and connected hosts.
● open in this Emacs, ○ attached elsewhere.  \"Output\" is the time
since the session last printed something.
\\{emux-list-mode-map}"
  (setq tabulated-list-format
        [("" 1 nil) ("Session" 18 t) ("Host" 12 t) ("Running" 12 t)
         ("Output" 7 nil :right-align t) ("Directory" 0 t)])
  (setq tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'emux--list-entries nil t)
  (tabulated-list-init-header))

;;;###autoload
(defun emux-list (&optional all)
  "List sessions on this machine and connected hosts.
With prefix ALL, also connect to every remembered host."
  (interactive "P")
  (let ((dir default-directory)
        (buf (get-buffer-create "*emux*")))
    (with-current-buffer buf
      (emux-list-mode)
      (setq default-directory dir
            emux--list-all all)
      (emux--list-entries)
      (tabulated-list-print))
    (pop-to-buffer buf)))

(defun emux-list-open ()
  "Show the session at point."
  (interactive)
  (pcase-let ((`(,host . ,name) (or (tabulated-list-get-id) (user-error "No session here"))))
    (emux--announce (emux--open host name))))

(defun emux-list-open-other-window ()
  "Show the session at point in another window."
  (interactive)
  (let ((emux-display 'window)) (emux-list-open)))

;;;; termose

(defun emux-termose-run (&optional name)
  "Run the termose composer's command in a new persistent session.
With a prefix argument, ask for the session NAME."
  (interactive (list (and current-prefix-arg (read-string "Session name: "))))
  (let ((raw (termose--text)))
    (when (string-empty-p raw) (user-error "Nothing to run"))
    (let ((cmd (termose-expand raw t))
          (dir (buffer-local-value 'default-directory (termose--composer))))
      (setq termose-history (cons raw (delete raw termose-history)))
      (termose-cancel)
      (setq termose--target (emux-run cmd name dir)))))

(with-eval-after-load 'termose
  (define-key termose-mode-map (kbd "C-c C-p") #'emux-termose-run)
  (with-demoted-errors "emux: %S"
    (transient-append-suffix 'termose-dispatch "C-j"
      '("C-p" "run in a new persistent session" emux-termose-run))))

;;;; Keys

;;;###autoload (autoload 'emux-command-map "emux" nil t 'keymap)
(defvar emux-command-map
  (let ((m (make-sparse-keymap)))
    (define-key m "r" #'emux-restore)
    (define-key m "c" #'emux-new)
    (define-key m "x" #'emux-run)
    (define-key m "s" #'emux-switch)
    (define-key m "l" #'emux-list)
    (define-key m "h" #'emux-scrollback)
    (define-key m "R" #'emux-rename)
    (define-key m "d" #'emux-detach)
    (define-key m "k" #'emux-kill)
    m)
  "Keymap of emux commands; bind it to a prefix key.")
(fset 'emux-command-map emux-command-map)

(provide 'emux)
;;; emux.el ends here
