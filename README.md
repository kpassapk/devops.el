# devops.el: Infrastructure as org files

[![MELPA](https://melpa.org/packages/devops-badge.svg)](https://melpa.org/#/devops)
[![Tests](https://github.com/kpassapk/devops.el/actions/workflows/test.yml/badge.svg)](https://github.com/kpassapk/devops.el/actions/workflows/test.yml)
[![Emacs 31.1+](https://img.shields.io/badge/Emacs-31.1%2B-7F5AB6?logo=gnuemacs&logoColor=white)](https://www.gnu.org/software/emacs/)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

`devops.el` helps you to manage infrastructure with org mode. Infrastructure here may be servers, containers, serverless functions, DNS... up to you.

## Installation

From [MELPA](https://melpa.org/#/devops):

```
(use-package devops
  :ensure t
  :config (devops-mode 1))
```

Or straight from GitHub:

```
(use-package devops
  :ensure t
  :vc (:url "https://github.com/kpassapk/devops.el")
  :config (devops-mode 1))
```

Enable optional features:

```
(use-package devops
  :ensure t
  :custom
  (devops-enable-session-async t)    ; async sessions (recommended), see below
  :config
  (devops-mode 1)
  (require 'devops-lob)               ; per-heading :TOOLS:
  (devops-lob-mode 1)
  (require 'devops-drift))            ; M-x devops-drift
```

## Why?

Org mode, built into emacs, provides support for literate programming via Org Babel.  Org mode can also "tangle" its source code blocks, pushing them out as individual files in the file system.  This is a pretty good base for [literate devops](https://howardism.org/Technical/Emacs/literate-devops.html), especially if we use some little-known features of org mode:

### 1. Remote commands in org-babel

Emacs can run any command in a code block remotely, if it has a remote `:dir` property:

```org
#+begin_src sh :dir /ssh:server-user@example.com:
whoami
#+end_src

: server-user
```

See the [org-babel-examples](https://github.com/dfeich/org-babel-examples/blob/master/shell/shell-babel.org#41-dir) repo for more.

### 2. Tangling remotely

Tangling also works remotely when the `:tangle` header points to a server.

### 3. Noweb can execute source blocks

This is not immediately obvious: Noweb, which allows you to splice in named blocks by referring to them in double angle brackets (`<< ... >>`), can also execute source code blocks and interpolate the result.

This is useful for handling secrets:

```org
#+NAME: API-KEY
#+BEGIN_SRC sh
op item get "Some Item" --fields label=credential --reveal
#+END_SRC

#+BEGIN_SRC yaml :tangle /ssh:server-user@example.com:.config/file.yaml :noweb yes
---
api-key: <<API-KEY()>>
#+END_SRC

```

(Note the parentheses in `API-KEY()`).

### Limitations

There are some shortcomings and annoyances, however:

1. Long-running commands (like `apt-get update`) can lock up emacs for an extended period of time. In devops workflows, most of the work is remote, so the experience is... choppy. Even worse, if a command asks for input your emacs might become unresponsive.

2. Each source block can only have a single `:dir`. This makes the following typical use cases difficult:

  - Uploading the same content to multiple servers
  - Running the same command on multiple servers

3. tangling scope is either too small or to wide. The `org-babel-tangle` function tangles the entire buffer by default, or alternatively a single source code block. Tangling an entire buffer might be risky, and tangling every single block gets annoying.

4. When describing an actual production environment, it's easy to end up with duplicate `/ssh:someuser@someserver:somedirectory/...` `:dir` properties all over the file. This is difficult to scan.

5. Tangling ignores `:dir`. If you are uploading a file and then running a server command next to it, now the server needs to go in two places. (`:dir` and `:tangle`)

**A partial solution: named locations**

The last two can be mitigated using elisp to name remote locations:

```
#+begin_src emacs-lisp
(setq-local my-server "/ssh:example1.com:")
#+end_src

#+begin_src sh :dir (identity my-server)
(do-stuff)
#+end_src

#+begin_src conf :tangle (concat my-server ".config/service.conf")
(configure-stuff)
#+end_src
```

This "named location" technique is a great way to organize things, and does not require any additional packages. As long as you remember to execute the elisp block first, you're good to go.

### devops.el

`devops.el` builds on this basic technique.
- It lets you work with _named targets_, like the previous example, but without elisp
- It wires up async functionality with no extra dependencies or syntax, avoiding lock-ups
- It allows for multiple remotes and multiple tangle targets
- It adds some advanced features like _drift detection_
- And more!

In general, it makes the whole experience of using org mode notebooks for infrsatructure tasks smoother and more DWIM.

## Devops-flavored Org Mode

This package works with "targets" defined at the top of the file, which also appear in heading tags:

```org
#+TARGET: server1 /ssh:example1.com:
#+TARGET: server2 /ssh:example2.com:

* Do something on server1               :server1:
* Do something on server2               :server2:
```

Each `#+TARGET` names a tag and then its target, like org's `#+LINK`. The older
form, `#+TARGET: /ssh:example1.com: (server1)`, still works.

Source code blocks under a heading tag that matches a target (a "target tag") execute in on the server, instead of locally:

```org
#+TARGET: server1 /ssh:example1.com:
#+TARGET: server2 /ssh:example2.com:

* Do something on server1               :server1:

#+BEGIN_SRC sh
hostname
#+END_SRC

: example1.com

* Do something on server2               :server2:

#+BEGIN_SRC sh
hostname
#+END_SRC

: example2.com
```

Note that the above source code blocks do not have a `:dir` property. It is set implicitly to the
target server (`example1.com` / `example2.com`) based on the heading tag (`server1` / `server2`).

You can use more than one tag, if a command has multiple targets.

```org
* Do something on both server1 and server2             :server1:server2:

#+BEGIN_SRC sh
hostname
#+END_SRC
```

At the moment, if you have more than one server tag, and you press `C-c C-c`, you will be prompted
for the server using completing-read. In the future, it would be nice to run multiple commands in
parallel, though I haven't identified yet how to best do this.

### Tangling

Tangling obeys the same targets. This will create `~/foo.txt` in `server1`:

```org
* Upload a file to server1                              :server1:

#+BEGIN_SRC txt :tangle "~/foo.txt"
... contents of foo.xt ...
#+END_SRC
```

You can tangle a file to multiple servers. This will create `~/foo.txt` on both
`server1` and `server2`:

```org
* Upload a file to server1 and server2                  :server1:server2:

#+BEGIN_SRC txt :tangle "~/foo.txt"
... contents of foo.xt ...
#+END_SRC
```

### Disabling with :target nil

Sometimes you may want to "turn off" the target for a single block. This is useful for locally
processing the output of the code block.

For example, let's say we have a `TARGET` that points to a Podman container in a server:

```org
#+TARGET: container /ssh:server.com|podman:my-container:
```

We can chain together a remote command and a local processing step as follows:

```org
* Service status                                      :container:

#+NAME: status
#+BEGIN_SRC sh
some-cli status --json
#+END_SRC

#+BEGIN_SRC sh :stdin status :target nil
jq -r '.services
  | to_entries[]
  | select(.value.state != "running")
  | "\(.key)\t\(.value.state)\t\(.value.health)"'
#+END_SRC
```

This will work even if the `jq` command is not installed in the container :)

## Drift detection

`devops-drift` shows a `*Drift Report*` buffer, telling you whtether code blocks and their 
tangle targets have identical content. 

![drift](./docs/images/devops-drift.gif)

The following keys are active in the diff report buffer:

| Key       | Action                                    |
|-----------|-------------------------------------------|
| `RET`     | jump to the source block behind the row   |
| `=`       | ediff the target against the tangled file |
| `d`       | diff them                                 |
| `g`       | re-run the check                          |

## Shell async sessions

There are several options for running background commands in emacs asynchronously:

1. [ob-async](https://github.com/astahlman/ob-async)
2. [ob-screen](https://howardism.org/Technical/Emacs/literate-devops.html#fnr.4)
3. [detached.el](https://sr.ht/~niklaseklund/detached.el)

In recent org mode versions (Org 9.7+), `ob-shell` provides a built-in
async mechanism. Source blocks with `:session foo :async yes` will
print a [UUID placeholder][ob-shell-uuid]. Once the background command finishes, the
placeholder gets replaced with the output.

![ob-shell-async](./docs/images/ob-shell-async.gif)

[ob-shell-uuid]: https://github.com/emacs-straight/org/blob/master/ob-shell.el#L381C32-L381C43

When `devops-enable-session-async` is enabled, blocks are executed as if you had written 
the `session` and `async` headers yourself. For example,

```org
#+TARGET: example /ssh:example.com:

* Update packages :example:

#+begin_src sh :results output
  apt-get update
#+end_src
```

injects these `dir`, `session` and `async` headers:

```org
#+begin_src sh :results output :dir /ssh:example.com: :session "devops:/ssh:example.com:" :async yes
  apt-get update
#+end_src
```

To enable, set `devops-enable-session-async`.

```elisp
(setq devops-enable-session-async t)
```

Up to `devops-session-pool-size` (default 2) sessions can run in parallel per target.
They are named after the target, `devops:/ssh:example.com:` and
`devops:/ssh:example.com:<2>`, so headings and files that use the same
target share them.

![pool](./docs/images/devops-async-pool.gif)

When they are all busy, running another block is an error.

The sessions in a pool share nothing, so don't write blocks that rely on
a `cd` or `export` from an earlier block. A block with its own
`:session` header runs in that session, outside the pool.

`M-x devops-goto-session` pops to a session of the heading's target, and
`M-x devops-restart-session` kills all of them.

`devops.el` inhibits reading inputs from stdin, so that commands don't swallow the end marker.

Caveats:

- Only works with `:results output`
- Can break with fancy prompts. (You're not putting fancy prompts on your servers anyway, right??)

## Terminal DWIM command

I often like using a separate terminal to run most commands, instead of emacs.
This package provides a `devops-open-terminal-dwim` command, which opens a terminal at the heading's target (or at `default-directory` when the heading has none).

Any `var` references become environment variables loaded into the (usually remote) 
shell. The source block content is copied to the clipboard, so you can do 
`devops-open-terminal-dwim`, then paste, and you will be running the command at the correct location.

`devops-terminal-program` picks the terminal:

- `ghostty` (default): opens an external [Ghostty](https://ghostty.org) window, running `ssh` for a remote target.
- `ghostel`: opens a [ghostel](https://github.com/dakra/ghostel) terminal inside Emacs, reaching a remote target through TRAMP. Each target gets its own buffer (`*ghostel /ssh:web1:/srv/app/*`), reused on the next call. When that terminal is already open, the `export` lines and the block body are pasted at its prompt, so you only press `RET`. A new terminal gets the variables in its environment, and you yank the body yourself (`C-y`): its shell isn't at a prompt yet, and a paste would run line by line.

```elisp
(setq devops-terminal-program 'ghostel)
```

### Run a block in the terminal

`M-x devops-run-in-terminal` runs the shell block at point in that ghostel terminal, whatever `devops-terminal-program` is. Use it for commands babel handles badly: ones that ask for a password, follow a log (`tail -f`), or take over the screen (`htop`). The block runs at its `:dir`, else its heading's target (unless `:target nil`), else `default-directory`, with its `:var` arguments exported. A terminal that is busy with a command is left alone.

## devops-lob

`devops.el` uses org's Library of Babel (LOB) to save commonly used server commands. 

Any project with a `tools.org` at its root can expose named org-babel blocks as reusable tools. `devops-lob` loads and unloads these per-project.

Nothing loads automatically: run `devops-lob-load-project-tools` to put the project's `tools.org` into the global library, or name tools per heading (below) with `devops-lob-mode` on. It works without `devops-mode`; with `devops-mode` on, a `#+call:` under a tagged heading runs on that heading's target.

```elisp
(devops-lob-mode 1)
```

### Tools per heading

A heading can name its own tool files. Org accumulates `:TOOLS+:` down the outline; children inherit and siblings get nothing:

```org
* Deploy
:PROPERTIES:
:TOOLS:   [[target:forge:tools.org]]
:TOOLS+:  [[target:devops_el:tools.org]]
:END:
```

A link is `[[target:TAG:PATH]]` or `[[file:PATH]]`, with or without a description. Files load in order and the last one wins. A `#+call:` looks in named blocks of the buffer, then these tools, then the global Library of Babel, and so do `:var` and noweb references, so a tool can use another tool. A call uses the tools of the heading it is written under.

With `devops-enable-session-async` on, a bare `#+call:` runs async in the target's session, like a source block. To run one in the foreground, write `:session none` on the call, on the tool in its `:TOOLS:` file, or in the calling heading's `:header-args:`. On a block in the global library it is not seen: put it on the call.

The tools files are only looked at for a name the buffer does not have. They are read from disk as saved (unsaved edits in a buffer don't count), and re-read only when their modification time or size changes (`devops-lob-clear-cache` forces it). A file that cannot be read, or a `:TOOLS:` value with no link, is an error at the call rather than a silent fall through to the global library. Needs `devops-lob-mode`.

### tools.org commands

| Command                           | Description                                       |
|-----------------------------------|---------------------------------------------------|
| `devops-lob-load-project-tools`   | Load `tools.org` from current project root        |
| `devops-lob-unload-project-tools` | Remove current project's tools from LOB           |
| `devops-lob-reload-project-tools` | Unload then reload (pick up edits to `tools.org`) |
| `devops-lob-unload-all`           | Remove all devops-tracked LOB entries             |
| `devops-lob-tool-blocks`          | List loaded entries (name, language, `:var`s)     |

