# The cells add-on's REPL runs this at start (PYTHONSTARTUP, which IPython also
# runs): it defines _lx(n), which the editor sends to run code it wrote to the
# file n.py in LITE_XL_CELLS_DIR: the source file's name, the line the code
# starts at, then the code. Compiled under the source's name and lines, so
# tracebacks and breakpoints point there. The value of a last expression is
# shown, as for a line typed at the prompt (not after a trailing ";").


def _lx(n):
    import ast, os, sys, textwrap
    ip = None
    if "IPython" in sys.modules:
        ip = sys.modules["IPython"].get_ipython()
    path = os.path.join(os.environ["LITE_XL_CELLS_DIR"], "%d.py" % n)
    try:
        with open(path, encoding="utf-8") as f:
            filename = f.readline().rstrip("\n")
            line = int(f.readline())
            code = f.read()
        os.remove(path)
    except OSError as e:
        print("cells:", e, file=sys.stderr)
        return
    code = textwrap.dedent(code)
    if ip is not None:
        # %magics and !commands to Python (line for line, but for cell magics)
        code = ip.transform_cell(code)
    # padded to its lines in the file
    code = "\n" * (line - 1) + code
    ns = _lx.__globals__
    try:
        tree = ast.parse(code, filename)
        last = None
        if tree.body and isinstance(tree.body[-1], ast.Expr) and not code.rstrip().endswith(";"):
            last = ast.Expression(tree.body.pop().value)
        exec(compile(tree, filename, "exec"), ns)
        if last is not None:
            sys.displayhook(eval(compile(last, filename, "eval"), ns))
    except SystemExit:
        raise
    except BaseException as e:
        # without this function's frame
        tb = e.__traceback__.tb_next if not isinstance(e, SyntaxError) else None
        e.__traceback__ = tb
        sys.last_type, sys.last_value, sys.last_traceback = type(e), e, tb
        sys.last_exc = e  # for pdb.pm()
        if ip is not None:
            ip.showtraceback((type(e), e, tb))
        else:
            sys.excepthook(type(e), e, tb)


# the user's own startup file, which this one replaces
if __import__("os").environ.get("LITE_XL_PYTHONSTARTUP"):
    with open(__import__("os").environ["LITE_XL_PYTHONSTARTUP"]) as _lx_f:
        exec(compile(_lx_f.read(), _lx_f.name, "exec"))
    del _lx_f
