## Build Plugin

The build plugin works on a set of *targets*, that are either specified by a combination of the project config and user config, or, if no targets are specified, inferred automatically from the installed build backends.

### Targets

Targets are the basis of the build plugin. Different build systems can co-exist simultaneously. By default, there are only three fields in a target:

* `name`: The identifier of the target.
* `binary`: The path to the primary executable.
* `backend`: Either the backend itself, or the name of a registered backend.
* `wd`: The working directory to run the `binary` in when executed.
* `run`: The command necessary to execute this target: a function of the target returning a command (see below), or a program. If blank, will execute `binary`.

### The build terminal

Builds, cleans and runs happen in a terminal, a tab in the bottom panel (f6 shows or hides it; its title is the build's status). Each command a backend runs gets a pty of its own in it, after the output of the commands before, so colors, progress lines and ctrl+c work as in a shell, and a program run reads the keyboard. A dim line shows each command; a line at the end says how the build went.

Lines in gcc's and clang's format, `file:line:column: type: message`, or MSVC's, `file(line,column): type code: message`, are found as they're written, with paths relative to the command's directory, or to the one make or ninja says it's entering. Clicking one opens its file there; f4 and shift+f4 go to the next and previous error or warning of the last build, and the status bar shows how many there were (or that it failed). Clicking that, or Show Problems in the build menu (`build:show-problems`), opens the Problems panel: the last build's errors, warnings and notes, filled in as it runs. Selecting one there (arrow keys, a click) shows its file and marks it in the terminal; Enter or a double click goes there, as in project search's results.

### Backends

Backends **should** supply the following methods:

* `build(target, callback)`: Builds the specified target, then calls `callback(status)` with the exit status (0 for success).
* `clean(target, callback)`: Cleans the specified target, then calls `callback(status)`.

These run in a thread. A command runs with `build.run_command(cmd, on_done)`: `cmd` is a list, the program then its arguments, with optional `cwd` (default: the project's directory) and `env` (variables added); `on_done(status)` is called once it exits, and can run the next one. A backend's build usually ends with `build.run_command(cmd, callback)`. `build.shell_command(line)` is the command running a command line with the shell (`$SHELL -c`, or `cmd /c` on Windows), and `build.shell_quote(word)` quotes a word for it.

Backends **can** supply the following methods:

* `infer()`: Called in a coroutine; returns the list of targets that this backend supports for this project.
* `priority`: The order in which `infer` is called, so build systems can act as fallbacks. Default 0, sorting ascending.
* `run(target, arguments)`: Returns the command (as for `build.run_command`) running the target; `build.get_run_command` makes one from a program and arguments.
* `parse_compile_line(line)`: Finds a message in a line of output (see `build.parse_compile_line`), for a format other than gcc's.
* `run_problems`: When true, the messages found in a run's output are problems too (Problems, f4), as a build's are; a target's own `run_problems` does the same for it.
* `arguments_key(target)`: What the arguments last used with a run are remembered under, in place of the target (python: the file run). The backend's `run` then gets nil for none given, and looks them up with `build.previous_arguments(key)`.
* `run_text(target)`: What runs, as shown before the arguments when they're asked for (default: the binary).
* `debug_options(target)`: What the debug add-on runs for the target, as its launch options (`plugins.debug.session`'s `debug.launch_options`: `program` or `module`, `arguments`, `cwd`, `env`, `adapter`...), for targets that aren't a binary gdb runs (python's, under debugpy). Called when debugging starts; may raise an error. `can_debug(target)` says (cheaply) whether a target has them; without `debug_options`, the debugger runs the target's binary.

#### make

The `make` backend engages with `Makefile`s. If a `Makefile` exists, by default, the backend will infer the "all" target, which will simply call `make` with no arguments.

#### shell

The `shell` backend engages with a file called `build.sh` (on Windows also `build.bat` or `build.cmd`, run by `cmd`, which come first). If one exists, by default the backend will infer a `debug` target, which will call it with `-g`, and a `release` target, which will call it with no arguments.

#### meson

The `meson` backend engages with a `meson.build` file. If a `meson.build` file exists, by default will infer a `debug` target, which if the directory `build-debug` doesn't exist will create it, and call `meson setup build-debug`. It will then call `ninja -C build-debug`.

#### vscode

The `vscode` backend reads VS Code's `.vscode/launch.json` and `.vscode/tasks.json` (comments and trailing commas allowed, with the `linux`/`osx`/`windows` overrides). Each launch configuration with `"request": "launch"` is a target: building runs its `preLaunchTask` (after the tasks in its `dependsOn`, in sequence), and running starts its `program` with its `args`, in its `cwd`, with its `environment` (or `env`). For the native debugger types (`cppdbg`, `gdb`, `lldb`), the debug plugin debugs that program the same way, after the configuration's `setupCommands`; Python ones (`debugpy`, `python`) run their `program` (`${file}` being the file when run) or `module` with their `python` or the python backend's interpreter, their tracebacks found as errors, and the debug plugin debugs them under debugpy, passing it the configuration's other fields (`justMyCode`, `stopOnEntry`, ...); other types with a `command` (`node-terminal`) or a `program` are only run. Each task is a target too, build only: `shell` tasks run their command line with `$SHELL -c` (`cmd /c` on Windows, or `options.shell`), `process` and `cppbuild` tasks run their command directly, in `options.cwd` with `options.env`. Errors are found as gcc's or MSVC's (`$gcc`, `$msCompile`).

Variables: `${workspaceFolder}`, `${workspaceFolderBasename}`, `${file}`, `${relativeFile}`, `${fileBasename}`, `${fileBasenameNoExtension}`, `${fileDirname}`, `${fileExtname}`, `${lineNumber}`, `${selectedText}`, `${cwd}`, `${userHome}`, `${pathSeparator}` and `${env:NAME}`. Not supported: other variables, other problem matchers, background tasks, `presentation`, parallel `dependsOrder`, compound and attach configurations, `stopAtEntry`.

Targets are found again when either file is saved, and on changing project.

#### python

In a project that looks like a Python one (`pyproject.toml`, `setup.py`, `setup.cfg`, `requirements.txt`, `Pipfile`, `.venv`, or a `.py` file at its top), the `python` backend infers:

* `Python file`: runs the current file (the active one if it's Python, else the one active before, else the one run last), saved first if it has changes, with `python <file>` in the project's directory. Arguments given with ctrl+shift+e are remembered per file.
* `-m <package>`: for each package with a `__main__.py`, at the top or in `src/` (added to `PYTHONPATH`).

The debug add-on debugs these two as they run (Build and Debug, f5), under debugpy, which must be installed in the interpreter (`pip install debugpy`).
* `ruff check` and `ty check`, if they're installed (beside the interpreter, or on PATH): building runs them over the project, with `--output-format=concise`. ruff's findings are warnings (syntax errors errors); ty's are as it says (`error[rule]`, `warning[rule]`).

The interpreter is found as ty finds it: `VIRTUAL_ENV`, else the project's `.venv`, else `python3` on PATH (`python` on Windows); `config.plugins.build.python` overrides it. A venv's runs with `VIRTUAL_ENV` set and its `bin` first on PATH, as if activated. The cells add-on uses the same (`python.interpreter`, `python.environment`).

Tracebacks in a run's output are problems: each `File "...", line N` is a note, but the innermost frame in the project, which is an error with the exception as its message; chained exceptions each give one.

#### internal

If no other backend has engaged, internal will look for a `src` folder. If it finds it, it will automatically compile every `*.c` or `*.cpp` file in there with standard build parameters, writing a makefile for it under `obj` that `make` runs. 
You can specify also the following types of flags in the target:

* `cflags` - Compile flags to pass while compinling object files for \*.c files.
* `cxxflags` - Compile flags to pass while compiling object files for \*.cpp files.
* `ldflags` - Linking flags to pass while linking together your object files.
* `type` - The type of output to produce. Possible values are `static`, `shared` and `executable`. Default is `executable`.
* `binary` - The resulting target name for the binary.


### Example Config

When setting up a project, you had a makefile driven project, you could place the following in your project module to get 5 targets, 3 of which are executable:

```lua
config.plugins.build.targets = {
  { name = "TestSanity", binary = "bin/01sanity" },
	{ name = "LibraryDebug" },
	{ name = "LibraryRelease" },
	{ name = "WebserverDebug", binary = "bin/searchserver" },
	{ name = "WebserverRelease", binary = "bin/searchserver" }
}
config.plugins.build.type = "make"
```


