using DaemonMode
using Logging
using Random
using Test
using Sockets


function init_server(port)
    task = @async serve(port, async=false)
    sleep(1)
    return task
end

function end_server(task, port)
    sendExitCode(port)
    wait(task)
end



function test_evalfile(file; port)
    task = init_server(port)
    buffer = IOBuffer()
    runfile(file, output=buffer, port=port)
    output = String(take!(buffer))
    end_server(task, port)
    return output
end

function test_evalcode_file(file; port)
    task = init_server(port)
    buffer = IOBuffer()
    code = runfile(file, output=buffer, port=port)
    output = String(take!(buffer))
    end_server(task, port)
    return output, code
end


function test_evalfiles(files; port)
    task = init_server(port)
    buffer = IOBuffer()
    outputs = String[]

    for file in files
        runfile(file, output=buffer, port=port)
        push!(outputs, String(take!(buffer)))
    end

    end_server(task, port)
    return outputs
end

@testset "Start Server" begin
    port = 3001
    @test_throws Base.IOError connect(port)
    task = @async serve(port, async=false)
    sleep(1)
    sendExitCode(port)
    wait(task)
end

@testset "runFile" begin
    files = ["hello.jl", "hello2.jl", "print.jl"]
    expected = ["Hello, World!\n", "Hello, World\n\nBye, World!\n", "Hello, World"]
    outputs = test_evalfiles(files, port=3002)

    for (expected, output) in zip(expected, outputs)
        @test output == expected
    end
end

@testset "runExpr" begin
    port = 3003
    task = @async serve(port, async=false)
    sleep(1)

    buffer = IOBuffer()
    expr = "x = 3 ; for i = 1:x ; println(i) ; end\n"
    runexpr(expr, output=buffer, port=port)
    output = String(take!(buffer))
    @test output == "1\n2\n3\n"

    buffer = IOBuffer()
    expr = "begin
        x = 2
        for i = 1:2
            println(i)
        end
    end"
    runexpr(expr, output=buffer, port=port)
    output = String(take!(buffer))
    @test output == "1\n2\n"

    expr = "begin
        x = 2
        for i = 1:2
            println(i)
        end
    end

    "

    runexpr(expr, output=buffer, port=port)
    output = String(take!(buffer))
    @test output == "1\n2\n"
    @test istaskdone(task) == false

    sendExitCode(port)
    wait(task)
end

@testset "runConflict" begin
    files = ["conflict1.jl", "conflict2.jl"]
    outputs = test_evalfiles(files, port=3004)
    expected = ["f(1) = 2\n", "f + 2 = 3\n"]

    for (expect, output) in zip(expected, outputs)
        @test expect == output
    end
end

@testset "runFileError" begin
    port = 3004
    task = init_server(port)
    files = ["bad.jl", "hello.jl"]
    expected = [1, 0]

    buffer = IOBuffer()

    for (file, return_code) in zip(files, expected)
        code = runfile(file, output=buffer, port=port)
        @test code == return_code
    end

    end_server(task, port)
end



@testset "errors show their whole message" begin
    port = 3019
    task = init_server(port)
    for (file, wanted) in [("error_plain.jl", ["boom"]), ("error_lines.jl", ["first line", "second line"]),
                           ("error_custom.jl", ["a custom message"])]
        buffer = IOBuffer()
        @test runfile(file, output=buffer, port=port) == 1
        output = replace(String(take!(buffer)), r"\e\[.*?m" => "")
        @test all(text -> occursin(text, output), wanted)
        @test !occursin("MethodError", output)
    end
    end_server(task, port)
end

@testset "testInclude" begin
    output = test_evalfile("include_test.jl", port=3006)
    @test output == "6\n"
end

@testset "testLogs" begin
    output = test_evalfile("test_log1.jl", port=3007)
    lines = split(output, "\n")
    # Remove colors
    lines = replace.(lines, r"\e\[.*?m"=>"")
    @test occursin("Warning: warning 1", lines[1])
    @test occursin("another line", lines[2])
    @test occursin("last one", lines[3])
    @test occursin("test_log1.jl: 4", lines[4])
    @test occursin(r"Error: error 1", lines[5])
    @test occursin("test_log1.jl: 5", lines[6])
    @test occursin("Info: info 1", lines[7])
    @test occursin("test_log1.jl: 6", lines[8])
end


@testset "a log record keeps its keywords" begin
    output = test_evalfile("test_log_kwargs.jl", port=3019)
    lines = replace.(split(output, "\n"), r"\e\[.*?m" => "")
    @test occursin("Warning: a solve failed", lines[1])
    @test occursin("cause = :MaxSteps", lines[2])
    @test occursin("steps = 12", lines[3])
    @test occursin("note = \"first\\nsecond\"", lines[4])
    @test occursin("test_log_kwargs.jl: 1", lines[5])
end

@testset "the run's logger leaves with the run" begin
    before = Logging.global_logger()
    output = test_evalfile("test_log1.jl", port=3016)
    @test occursin("info 1", output)
    @test Logging.global_logger() === before
end

@testset "output keeps its order" begin
    output = test_evalfile("ordered.jl", port=3017)
    @test output == join(["line $i $part\n" for i in 1:20 for part in "abcd"])
end

@testset "testArgs" begin
    output = test_evalfile("args.jl", port=3008)
    lines = split(output, "\n")
    @test lines[1] == "String[]"
end

@testset "argument lines" begin
    # Lines from older clients and hand-written ones.
    @test DaemonMode.parse_arguments("arg1 \"arg2 is in quotes\" arg3") == ["arg1", "arg2 is in quotes", "arg3"]
    @test DaemonMode.parse_arguments("arg1 arg2  \"arg3 is in quotes\"") == ["arg1", "arg2", "arg3 is in quotes"]
    @test DaemonMode.parse_arguments("arg1 arg2  \"arg3 has escaped \\\"quotes\\\"") == ["arg1", "arg2", "arg3 has escaped \"quotes\""]
    @test DaemonMode.parse_arguments("\"\"") == String[]
    @test DaemonMode.parse_arguments("") == String[]
    @test DaemonMode.parse_arguments("\"it's\" 'a \"b\"'") == ["it's", "a \"b\""]
    @test DaemonMode.parse_arguments("\"C:\\Users\\x\"") == ["C:\\Users\\x"]
    @test DaemonMode.parse_arguments("\"a\" \"\" \"b\"") == ["a", "", "b"]
    # Property: parsing inverts quoting for any arguments.
    alphabet = ['a', 'é', ' ', '\t', '\n', '\r', '\\', '"', '\'', '\$', 'n', 'r', '(', ')']
    rng = Random.Xoshiro(66)
    for _ in 1:2000
        args = [String(rand(rng, alphabet, rand(rng, 0:6))) for _ in 1:rand(rng, 0:5)]
        line = DaemonMode.quote_arguments(args)
        @test !occursin('\n', line)
        @test DaemonMode.parse_arguments(line) == args
    end
end

@testset "arguments reach the script exactly" begin
    args = ["a b", "", "it's", "back\\slash", "quote\"d", "new\nline", "\$(error())", "\"]; error(); [\"", "tab\there"]
    output = let task = init_server(3015), buffer = IOBuffer()
        @test runfile("args_repr.jl", args=args, output=buffer, port=3015) == 0
        end_server(task, 3015)
        String(take!(buffer))
    end
    @test output == string(repr(args), "|", repr(args))
end


@testset "exit" begin
    output, code = test_evalcode_file("test_exit_0.jl", port=3009)
    @test output == "Before\n"
    @test code == 0
    output, code = test_evalcode_file("test_exit_1.jl", port=3009)
    @test output == "Before\n"
    @test code == 1
end

@testset "exit codes" begin
    for (file, expected, wanted) in [("test_exit_3.jl", "Before\n", 3), ("test_exit_default.jl", "Before\n", 0),
                                     ("test_exit_included.jl", "Before\n", 3), ("test_exit_glued.jl", "no newline", 5)]
        output, code = test_evalcode_file(file, port=3014)
        @test output == expected
        @test code == wanted
    end
end

@testset "end tokens" begin
    for code in [0, 1, 2, 3, 127, 255, -1]
        @test DaemonMode.split_end(DaemonMode.end_token(code)) == ("", code)
        @test DaemonMode.split_end("partial line" * DaemonMode.end_token(code)) == ("partial line", code)
    end
    # Clients older than exit codes stop at any `end` token and read `end_er` as an error.
    @test DaemonMode.end_token(0) == DaemonMode.token_ok_end
    @test DaemonMode.end_token(1) == DaemonMode.token_error_end
    @test startswith(DaemonMode.end_token(3), DaemonMode.token_error_end)
    @test isnothing(DaemonMode.split_end("ordinary output"))
end

@testset "testEval" begin
    output = test_evalfile("eval.jl", port=3010)
    @test output == "3\n"
end

@testset "eval defines in the script's module" begin
    output = test_evalfile("eval_module.jl", port=3018)
    @test output == "3 false\n"
end

@testset "testCodeloc" begin
    output = test_evalfile("fileandline.jl", port=3011)
    l = split(output)
    @test endswith(l[1], joinpath("test", "fileandline.jl"))
    @test l[2] == "7"
end

@testset "test PROGRAM_FILE" begin
    port = 3012
    task = init_server(port)
    eval_expr = ["-e", "using DaemonMode; runargs($port)"]
    cmd = Cmd([Base.julia_cmd()..., eval_expr..., "program_file.jl"])
    @test "PROGRAM_FILE: program_file.jl\n" == read(cmd, String)
    end_server(task, port)
end

"""Wait until a server answers at `port`; an empty connection leaves it serving."""
function wait_for_server(port)
    for _ in 1:100
        try
            close(connect(port))
            return
        catch e
            e isa Base.IOError || rethrow()
            sleep(0.1)
        end
    end
    error("no server answered at $port")
end

@testset "Unix socket" begin
    # Windows serves a path as a named pipe, which leaves no file behind.
    path = Sys.iswindows() ? "\\\\.\\pipe\\daemonmode-test-$(getpid())" : joinpath(mktempdir(), "daemon.sock")
    task = @async serve(path, async=false)
    wait_for_server(path)
    @test_throws ErrorException DaemonMode.listen_on(path)
    buffer = IOBuffer()
    @test runfile("hello.jl", output=buffer, port=path) == 0
    @test String(take!(buffer)) == "Hello, World!\n"
    sendExitCode(path)
    wait(task)
    if Sys.isunix()
        # A server that crashed leaves its socket file, which the next server replaces.
        crash = "using Sockets; listen(ARGS[1]); ccall(:_exit, Cvoid, (Cint,), 0)"
        run(`$(Base.julia_cmd()) --startup-file=no -e $crash $path`)
        @test issocket(path)
        task = @async serve(path, async=false)
        wait_for_server(path)
        @test runfile("hello.jl", output=IOBuffer(), port=path) == 0
        sendExitCode(path)
        wait(task)
        regular = joinpath(mktempdir(), "not_a_socket")
        write(regular, "")
        @test_throws ErrorException DaemonMode.listen_on(regular)
        @test isfile(regular)
    end
end

@testset "an empty connection leaves the server running" begin
    port = 3013
    task = init_server(port)
    close(connect(port))
    sleep(0.5)
    @test !istaskdone(task)
    @test runfile("hello.jl", output=IOBuffer(), port=port) == 0
    end_server(task, port)
end

@testset "a reply ends with its connection" begin
    port = 3020
    task = init_server(port)
    sock = connect(port)
    foreach(line -> println(sock, line), ["DaemonMode::runfile", pwd(), "eval.jl", "\"\""])
    reader = @async read(sock, String)
    @test timedwait(() -> istaskdone(reader), 60) === :ok
    @test endswith(fetch(reader), "DaemonMode::end_ok\n")
    end_server(task, port)
end

@testset "a client stops when the server closes the connection" begin
    port = 3021
    server = listen(Sockets.localhost, port)
    fake = @async begin
        sock = accept(server)
        foreach(_ -> readline(sock), 1:4)
        println(sock, "partial")
        close(sock)
    end
    client = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e "using DaemonMode; runfile(\"eval.jl\", port=$port)"`
    errors = Pipe()
    process = run(pipeline(client; stdout=devnull, stderr=errors); wait=false)
    close(errors.in)
    message = @async read(errors, String)
    @test timedwait(() -> process_exited(process), 300) === :ok
    @test process.exitcode == 1
    @test occursin("closed the connection", fetch(message))
    wait(fake)
    close(server)
end

@testset "a reply to a closed stream is dropped" begin
    pipe = Pipe()
    Base.link_pipe!(pipe; reader_supports_async = true, writer_supports_async = true)
    close(pipe.in)
    # A server that closed the stream after reading the client's end has no one to tell.
    @test DaemonMode.serverReplyError(pipe.in, ErrorException("a failure"), Base.StackTraces.StackFrame[], "script.jl") === nothing
    close(pipe.out)
end

@testset "a run leaves fds 1 and 2 on the server's own streams" begin
    # Regression: Julia's redirect restore ran `dup(2, 2)`, so fds 1 and 2 stayed on the last client's socket.
    if !Sys.iswindows()
        port = 3022
        file_of(fd) = (status = stat(RawFD(fd)); (status.device, status.inode))
        before = file_of.((1, 2))
        task = init_server(port)
        @test runfile("hello.jl", output=IOBuffer(), port=port) == 0
        @test file_of.((1, 2)) == before
        end_server(task, port)
    end
end
