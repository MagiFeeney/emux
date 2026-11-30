# Emux: Emacs as the Multiplexer

Emux is a persistent session manager built into Emacs that uses tmux. Tmux keeps a session alive even when the terminal closes or the connection drops. However, it has its own keybinding system, which can be unnecessarily cumbersome, especially when used with terminal emulators. Emux leverages tmux while integrating session management seamlessly with Emacs.

## Installation

```elisp
(use-package emux
  :ensure t
  :vc (:url "https://github.com/MagiFeeney/emux/" :rev :newest)
  :commands (emux-restore emux-new emux-run emux-switch emux-list)
  :bind-keymap ("C-c e" . emux-command-map))
```

## Keybindings

| Key                | Action                                                         |
|--------------------|----------------------------------------------------------------|
| `C-c e r`          |  open a session from this host here; several → pick (RET = last used) (`C-u`: choose from every host)                |
| `C-c e c`          | new session in this directory (`C-u`: name it)                 |
| `C-c e x`          | run a command in a new session                                 |
| `C-c e s`          | switch to any session on any host; a new name creates one      |
| `C-c e l`          | list all sessions                                              |
| `C-c e h`          | full history of a session in a buffer                          |
| `C-c e R`          | rename a session                                               |
| `C-c e d`          | detach: close its buffer, session keeps running                |
| `C-c e k`          | kill a session                                                 |

In a session buffer:

| Key                | Action                                                         |
|--------------------|----------------------------------------------------------------|
| `C-g`              | put it in the background; the window gets back what it showed  |
| `C-c C-k`          | end the session                                                |
| `exit` / `C-d`     | end the session from the shell                                 |
| `C-x k`            | detach: close the buffer, session keeps running                |

In a disconnected session buffer:

| Key                | Action                                                         |
|--------------------|----------------------------------------------------------------|
| `RET` / `g`        | reattach                                                       |
| `q`                | close the buffer                                               |

In `emux-list`:

| Key                | Action                                                         |
|--------------------|----------------------------------------------------------------|
| `RET`              | open the session here                                          |
| `o`                | open it in another window                                      |
| `s`                | send a command to it, without opening it                       |
| `i`                | interrupt it (C-c), without opening it                         |
| `h`                | its full history                                               |
| `r`                | rename                                                         |
| `d`                | detach                                                         |
| `k`                | kill                                                           |
| `g`                | refresh                                                        |
| `q`                | quit                                                           |

## Integrating with [Termose](https://github.com/MagiFeeney/termose)

You can combine with `termose` when sending a command to a new session (C-c C-p), which will be opened via `emux`

``` elisp
(with-eval-after-load 'termose
  (add-to-list 'termose-new-terminal 'emux-new))
```
