module DaemonMode

export serve, runfile, runargs, runexpr, sendExitCode

using Logging, LoggingExtras

using Crayons
using Crayons.Box

using Sockets

const PORT = 3000

function add_packages(fname::AbstractString)
end

function noreviser()
end

const first_time = Ref(true)
const token_runfile = "DaemonMode::runfile"
const token_runexpr = "DaemonMode::runexpr"
const token_exit = "DaemonMode::exit"
const token_client_end = "DaemonMode::client_end"
const token_server_async_end = "DaemonMode::async_end"
const token_server_sync_end = "DaemonMode::sync_end"
const token_ok_end = "DaemonMode::end_ok"
const token_error_end = "DaemonMode::end_er"
const token_end = "DaemonMode::end"

"""
    SystemExit(code)

Thrown by `exit(code)` in a script that the server runs, so the server lives on and the
client returns `code`.
"""
struct SystemExit <: Exception
    code::Int32
end

"""
    end_token(code)

The line that ends a reply: `end_ok` for code 0, `end_er` for code 1, and `end_er:CODE`
otherwise. Clients older than exit codes read every `end_er` as code 1.
"""
end_token(code::Integer) = code == 0 ? token_ok_end : code == 1 ? token_error_end : string(token_error_end, ":", code)

"""
    split_end(line)

Split the last line of a reply into the script's output before the end token (its last
line, when it lacks a newline) and the exit code. Returns `nothing` for a line with no
end token.
"""
function split_end(line::AbstractString)
    found = match(r"DaemonMode::end_(ok|er)(?::(-?\d+))?$", line)
    isnothing(found) && return nothing
    code = found[1] == "ok" ? 0 : isnothing(found[2]) ? 1 : parse(Int, found[2])
    return (line[1:prevind(line, found.offset)], code)
end

"""The exception a script threw, inside the `LoadError`s of the files that included it."""
function script_exception(e)
    while e isa LoadError
        e = e.error
    end
    return e
end


"""
    serve_sync(port=3000, shared=false, print_stack=true, async=false)

Run the daemon, running all files and expressions sended by the client function.

# Optionals

- port: TCP port of localhost to listen on (an integer, default=3000), or the path of
  a Unix socket (a string). Any local process can connect to a TCP port; a Unix
  socket admits only processes with write permission on its file, so prefer it
  where other users or untrusted programs share the machine.
- shared: Share the environment between calls. If it is false (default) each run
  has its own environment, so the variables/functions are not shared.
- print_stack: Print the complete stack when there is an error. By default it is true.
- async: Run the clients in different clients at the same time.
- threaded: Run each client in a new thread (true by default if async is true).
"""
function serve(port=PORT, shared=missing; print_stack=true, async=true, threaded::Union{Bool,Nothing}=nothing)
    # threaded implies async by default
    if isnothing(threaded)
        threaded = async
    end
    if isdefined(Main, :Revise) && Main.Revise isa Module && isdefined(Main.Revise, :revise) && Main.Revise.revise isa Function
        reviser = Main.Revise.revise
    else
        reviser = noreviser
    end
    if (async)
        return serve_async(port, shared, reviser, print_stack=print_stack, threaded=threaded)
    else
        return serve_sync(port, shared, reviser; print_stack=print_stack)
    end

end

"""
    listen_on(port)

Listen on TCP `port` of localhost (an `Integer`) or on the Unix socket at path `port`
(an `AbstractString`; a named pipe on Windows). A socket file that no server answers,
left by a server that crashed, is removed first.
"""
listen_on(port::Integer) = Sockets.listen(Sockets.localhost, port)

function listen_on(path::AbstractString)
    if Sys.isunix() && ispath(path)
        issocket(path) || error("$path exists and is not a socket")
        answered = try
            close(Sockets.connect(path))
            true
        catch e
            e isa Base.IOError || rethrow()
            false
        end
        answered && error("a server already listens on $path")
        rm(path)
    end
    return Sockets.listen(path)
end

function async_process(sock, shared, print_stack, continue_server, reviser)
    try
        mode = readline(sock)

        if isempty(mode)
            # A probe or a client that left before its request: no reason to stop serving.
        elseif mode == token_runfile
            serverRunFile(sock, coalesce(shared, false), print_stack, reviser)
        elseif mode == token_runexpr
            serverRunExpr(sock, coalesce(shared, true), print_stack, reviser)
        elseif mode == token_client_end
            println(sock, token_server_async_end)
            continue_server[] = false
        else
            println(sock, "Error, unrecognised mode, expected (\"runFile()\", \"runExpr()\" or \"exit()\", but received \"$mode\"")
            continue_server[] = false
        end
    finally
        # The client reads to the end of the reply; an open connection would also leak its descriptor.
        close(sock)
    end
end

function serve_async(port=PORT, shared=missing, reviser=noreviser; print_stack=true, nicely=true, threaded::Bool)
    server = listen_on(port)
    current = pwd()
    continue_server = Threads.Atomic{Bool}(true)
    tasks = Task[]

    while continue_server[] && isopen(server)
        sock = accept(server)

        if threaded
            task = Threads.@spawn begin
                async_process(sock, shared, print_stack, continue_server, reviser)
            end
        else
            task = @async begin
                async_process(sock, shared, print_stack, continue_server, reviser)
            end
        end

        push!(tasks, task)
    end

    if nicely
        # wait all pending tasks
        for task in tasks
            try
                wait(task)
            catch e
            end
        end
    end

    close(server)
end

function serve_sync(port=PORT, shared=missing, reviser=noreviser; print_stack=true)
    server = listen_on(port)
    current = pwd()
    continue_server = true

    while continue_server
        sock = accept(server)
        try
            mode = readline(sock)

            if isempty(mode)
                # A probe or a client that left before its request: no reason to stop serving.
            elseif mode == token_runfile
                serverRunFile(sock, coalesce(shared, false), print_stack, reviser)
            elseif mode == token_runexpr
                serverRunExpr(sock, coalesce(shared, true), print_stack, reviser)
            elseif mode == token_client_end
                println(sock, token_server_sync_end)
                continue_server = false
            else
                println(sock, "Error, unrecognised mode, expected (\"runFile()\", \"runExpr()\" or \"exit()\", but received \"$mode\"")
                continue_server = false
            end
        finally
            # The client reads to the end of the reply; an open connection would also leak its descriptor.
            close(sock)
        end
    end

    close(server)
end

"""
    myshowerror(sock, e)

Print the whole message of `e` to `sock`, its first line in color. The message comes from
the latest world: the server's own world predates the script's `showerror` methods.
"""
function myshowerror(sock::IO, e)
    msg = sprint((io, e) -> Base.invokelatest(showerror, io, e), e)
    line, rest = occursin('\n', msg) ? split(msg, '\n'; limit=2) : (msg, nothing)
    posi = something(findfirst(':', line), 0)
    print(sock, RED_FG, BOLD, "ERROR: ")
    print(sock, Crayon(foreground=:white, bold=false), line[1:posi])
    print(sock, Crayon(foreground=:red, bold=false), line[nextind(line, posi):end])
    print(sock, Crayon(reset=true))
    isnothing(rest) || print(sock, '\n', rest)
end

function serverReplyError(sock, e)
    try
        myshowerror(sock, e)
        println(sock)
        println(sock, token_error_end)
    catch e
        if (e isa Base.IOError) && (abs(e.code) == abs(Libc.EPIPE) || !isopen(sock))
            # The client disconnected, or the server closed the stream after reading its end: nobody reads the reply.
        else
            rethrow()
        end
    end
end

function send_backtrace(sock, bt, fname)
    # `stacktrace` is public; `Base.process_backtrace` no longer takes a raw backtrace.
    stacks = stacktrace(bt)
    fullname = ""

    if !isempty(stacks)
        println(sock)
        println(sock, "Stacktrace:")
    end

    if !isempty(fname)
        fullname = joinpath(pwd(), fname)
    end

    for (i, stack) in enumerate(stacks)
        file = String(stack.file)

        if occursin("string", file) && !isempty(fullname)
            file = fullname
        end

        if occursin("loading.jl", file)
            return
        end

        print(sock, " [$i] ")

        print(sock, BOLD, stack.func)
        print(sock, Crayon(reset=true), " at ")
        print(sock, BOLD, file, ":", stack.line)
        println(sock, Crayon(reset=true))
    end
end

function serverReplyError(sock, e, bt, fname)
    try
        myshowerror(sock, e)
        send_backtrace(sock, bt, fname)
        println(sock)
        println(sock, token_error_end)
    catch e
        if (e isa Base.IOError) && (abs(e.code) == abs(Libc.EPIPE) || !isopen(sock))
            # The client disconnected, or the server closed the stream after reading its end: nobody reads the reply.
        else
            rethrow()
        end
    end
end

function create_mylog(fname)
    function mylog(io, args)
        reset = Crayon(reset=true)
        color = reset
        type = string(args.level)

        if args.level == Logging.Warn
            color = Crayon(foreground=:yellow, bold=true)
            type = "Warning"
        elseif args.level == Logging.Error
            color = Crayon(foreground=:red, bold=true)
        elseif args.level == Logging.Info
            color = Crayon(foreground=:cyan, bold=true)
        end

        print(io, color, "┌ ", type, ": ", reset);
        lines = split(args.message, "\n")
        println(io, lines[1])

        for line in lines[2:end]
            println(io, color, "│ ", reset, line)
        end

        # As ConsoleLogger shows them: one `key = value` line per keyword, its further lines indented.
        for (key, val) in pairs(args.kwargs)
            key === :maxlog && continue
            text = val isa Tuple{Exception,Any} ? sprint(showerror, val...) : sprint(show, MIME"text/plain"(), val)
            value_lines = split(text, "\n")
            println(io, color, "│   ", reset, key, " = ", value_lines[1])
            for line in value_lines[2:end]
                println(io, color, "│     ", reset, line)
            end
        end

        module_str = string(args._module)
        module_str = replace(module_str, ".anonymous" => "")
        file = args.file

        if file == "string"
            file = joinpath(pwd(), fname)
        end

        println(io, color, "└ ", Crayon(foreground=:dark_gray), "@ ", module_str, " ", file, ": ", args.line, reset)
    end
end

function serverRun(run, sock, shared, print_stack, fname, args, reviser)
    code = 0

    try
        reviser()

        if shared
            redirect_stdout(sock) do
                redirect_stderr(sock) do
                    run(Main)
                end
            end
        else
            redirect_stdout(sock) do
                redirect_stderr(sock) do
                    m = Module()
                    # Scoped to the run's task and the tasks it starts: the server's own logger stays.
                    logger = MinLevelLogger(FormatLogger(create_mylog(fname), sock), Logging.Info)
                    # As `module` syntax defines them; Julia 1.14 gives every new module both already.
                    isdefined(m, :include) || Base.eval(m, :(include(arg) = Base.include($m, arg)))
                    isdefined(m, :eval) || Base.eval(m, :(eval(x) = Core.eval($m, x)))

                    # Interpolated as a value: an argument is never parsed as code.
                    Base.eval(m, :(ARGS = $(String[arg for arg in args])))
                    Base.eval(m, :(exit(code::Integer=0) = throw($SystemExit(code))))
                    # `stdout` and `stderr` are the socket here, so every write reaches the
                    # client in the order the script made it.
                    try
                        Logging.with_logger(() -> run(m), logger)
                    catch e
                        exited = script_exception(e)
                        exited isa SystemExit || rethrow()
                        code = exited.code
                    end
                end
            end

        end

        println(sock, end_token(code))

    catch e
        if print_stack
            serverReplyError(sock, e, catch_backtrace(), fname)
        else
            serverReplyError(sock, e)
        end
    end

end

"""
    quote_arguments(args)

The arguments line that `parse_arguments` reads back as `args`: each argument in double
quotes, with backslash, double quote, newline and carriage return escaped. An empty
argument is `''`, since a line of `""` alone means no arguments, as older clients send it.
"""
function quote_arguments(args)
    line = IOBuffer()
    for (i, arg) in enumerate(args)
        i > 1 && print(line, ' ')
        if isempty(arg)
            print(line, "''")
            continue
        end
        print(line, '"')
        for c in arg
            print(line, c == '\\' ? "\\\\" : c == '"' ? "\\\"" : c == '\n' ? "\\n" : c == '\r' ? "\\r" : c)
        end
        print(line, '"')
    end
    return String(take!(line))
end

"""
    parse_arguments(args_str::String)

Split an arguments line into arguments, the inverse of `quote_arguments`. Arguments are
separated by spaces. Inside double quotes, a backslash escapes a backslash, a double quote,
`n` (newline) or `r` (carriage return), and stays literal before any other character.
Single quotes keep their text literally. Outside quotes, a backslash escapes the next
character. A line of `""` alone means no arguments.
"""
function parse_arguments(args_str::AbstractString)
    args_str == "\"\"" && return String[]
    args_out = String[]
    current = IOBuffer()
    started = false
    state = :outside
    chars = collect(args_str)
    i = 1
    while i <= length(chars)
        c = chars[i]
        if state == :single
            c == '\'' ? (state = :outside) : print(current, c)
        elseif state == :double
            if c == '"'
                state = :outside
            elseif c == '\\' && i < length(chars) && chars[i + 1] in ('\\', '"', 'n', 'r')
                i += 1
                print(current, chars[i] == 'n' ? '\n' : chars[i] == 'r' ? '\r' : chars[i])
            else
                print(current, c)
            end
        elseif c == ' '
            started && push!(args_out, String(take!(current)))
            started = false
        else
            started = true
            if c == '"'
                state = :double
            elseif c == '\''
                state = :single
            elseif c == '\\' && i < length(chars)
                i += 1
                print(current, chars[i])
            else
                print(current, c)
            end
        end
        i += 1
    end
    started && push!(args_out, String(take!(current)))
    return args_out
end

"""
serverRunFile(sock, shared)

Run the source code of the filename push through the socket.

# Parameters

- sock: socket in which is going to receive the dir, the filename, and args to run.
- shared: Share the environment between calls. If it is false (default) each run
has its own environment, so the variables/functions are not shared.
"""
function serverRunFile(sock, shared, print_stack, reviser)
    fname = ""

    try
        dir = readline(sock)
        fname = readline(sock)
        args_str = readline(sock)
        args = parse_arguments(args_str)

        # Add it to allow ArgParse and similar packages
        empty!(ARGS)

        for arg in args
            push!(ARGS, arg)
        end

        Base.PROGRAM_FILE = fname

        first_time[] = true

        cd(dir) do
            serverRun(sock, shared, print_stack, fname, args, reviser) do mod
                Base.include(mod, fname)
            end
        end
    catch e
        serverReplyError(sock, e)
    end

end

"""
serverRunExpr(sock, shared)

Run the source code of the filename push through the socket.

# Parameters

- sock: socket in which is going to receive the code to run.
- shared: Share the environment between calls. If it is false (default) each run
has its own environment, so the variables/functions are not shared.
"""
function serverRunExpr(sock, shared, print_stack, reviser)

    try
        dir = readline(sock)
        expr = readuntil(sock, token_end) # Read until token_end to handle multi-line expressions

        cd(dir) do
            serverRun(sock, shared, print_stack, "",  String[], reviser) do mod
                include_string(mod, strip(expr))
            end
        end
    catch e
        serverReplyError(sock, e)
    end

end

"""
    reply_line(sock)

The next line of the server's reply. Throws `EOFError` when the server closed the
connection, so a client never waits on a server that died.
"""
function reply_line(sock)
    eof(sock) && throw(EOFError())
    return readline(sock)
end

"""
    runexpr(expr::AbstractString)

Ask the server to run julia code in a string pass as parameters.

# Parameters

- expr: Julia code to run in the server.

# Optionals

- port: Port (default=3000).
- output: stream in which it is shown the output of the run.
"""
function runexpr(expr::AbstractString ; output = stdout, port = PORT)
    try
        sock = Sockets.connect(port)
        println(sock, token_runexpr)
        println(sock, pwd())
        println(sock, expr)
        println(sock, token_end)

        token_size = length(token_ok_end)
        line = reply_line(sock)

        while (length(line) < token_size || !occursin(token_end, line))
            println(output, line)
            line = reply_line(sock)
        end

    catch e
        report_client_error(e)
    end
end

"""
    runfile(fname::AbstractString)

Ask the server to run a specific filename.

# Parameters

- fname: Filename to run.

# Optionals

- args: List of arguments (array of String, default=[]).
- port: Port (default=3000)
- output: stream in which it is shown the output of the run.
"""
function runfile(fname::AbstractString; args=String[], port = PORT, output=stdout)
    result = 0
    dir = dirname(fname)

    if isempty(dir)
        fcompletename = joinpath(dir, fname)
    else
        fcompletename = fname
    end
    try
        sock = Sockets.connect(port)
        println(sock, token_runfile)
        println(sock, pwd())
        println(sock, fcompletename)
        println(sock, quote_arguments(args))
        line = reply_line(sock)

        while isnothing(split_end(line))
            println(output, line)
            line = reply_line(sock)
        end

        last_output, result = split_end(line)
        print(output, last_output)
    catch e
        report_client_error(e)
        exit(1)
    end
    return result
end

"""Tell the user why a client request failed: the server closed the connection, or none answers."""
function report_client_error(e)
    if e isa EOFError
        println(stderr, "Error, the server closed the connection before the end of its reply.")
    else
        println(stderr, "Error, cannot connect with server. Is it running?")
    end
end

"""
    sendExitCode(port)

send the exit code, it closes the server.

# Optionals

- port: port to connect (default=3000).
"""
function sendExitCode(port=PORT)
    sock = Sockets.connect(port)
    println(sock, token_client_end)
    line = readline(sock)
    error = true

    if line == token_server_sync_end
        error = false
    elseif line == token_server_async_end
        error = false

        # For async it is need to create a new connection
        try
            sock = Sockets.connect(port)
            println(sock, token_client_end)
        catch e
        end
    end

    return error
end

"""
    runargs(port=PORT)

Ask the server to run all files in ARGS.

# Optionals

- port: Port of the server to ask (default=3000).
"""
function runargs(port=PORT)
    if isempty(ARGS)
        println(stderr, "Error: missing filename")
        exit(1)
    elseif !isfile(ARGS[1])
        println(stderr, "Error: file '$(ARGS[1])' doest not exist")
        exit(1)
    end

    result = runfile(ARGS[1], args=ARGS[2:end], port=port)
    exit(result)
end


end # module
