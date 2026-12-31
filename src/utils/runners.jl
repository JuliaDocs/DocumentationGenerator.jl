"""
    run_with_timeout(
        command; log=stdout, timeout = 5*60, name = "",
        wait_time = 1, verbose = true
    )

Runs `command` and pipes all output to `log`. The process will be terminated after
`timeout` seconds without any output. `name` describes the process in log messages,
and `verbose` determines whether meta-logs ("process started" etc.) will be printed.
"""
function run_with_timeout(
    command;
    log = stdout,
    timeout = 40 * 60,
    name = "",
    wait_time = 1,
    verbose = true,
    kill_timeout = 60,
    max_timeout = 3 * 60 * 60,
    )
    pushfirst!(command.exec, "setsid")
    @info ">> starting" command timeout kill_timeout max_timeout

    print_interval = 60 / wait_time
    print_in = print_interval

    out_io = IOBuffer()
    err_io = IOBuffer()
    out_file, err_file = "", ""
    if VERSION < v"1.1"
        out_file, out_io = mktemp()
        err_file, err_io = mktemp()
    end
    pipe = pipeline(command, stdout = out_io, stderr = err_io)
    process = run(pipe, wait = false)
    if VERSION < v"1.1"
        out_io = open(out_file)
        err_io = open(err_file)
    end
    job_start = timeout_start = time()
    task = @async begin
        logfallback = false
        io = try
            log isa String ? open(log, "w") : log
        catch err
            @error "Error opening logfile, falling back to stdout" error = err
            logfallback = true
            stdout
        end
        try
            tstart = time()
            verbose && @info("starting $name")
            while process_running(process)
                elapsed = time() - timeout_start
                total = time() - job_start
                if elapsed > timeout || total > max_timeout
                    verbose && @info("Terminating $name")
                    # Looked up now, since it cannot be once the process has exited.
                    pgid = get_pgid(getpid(process))
                    kill_pg(process, pgid)
                    # Handle scenarios where SIGTERM is blocked/ignored/handled by the process,
                    # or by a process it started, which can outlive it.
                    start_time = time()
                    while process_running(process) || process_group_running(pgid)
                        if time() - start_time > kill_timeout
                            verbose && @info("Killing $name")
                            kill_pg(process, pgid, true)
                            process_running(process) || break
                        end
                        sleep(min(5, kill_timeout))
                    end
                    break
                end
                errstr, outstr = readstr_buffer.((out_io, err_io))
                is_silent = length(errstr) == 0 && length(outstr) == 0
                isempty(outstr) || println(io, outstr)
                isempty(errstr) || println(io, errstr)

                # if something printed reset timeout
                if !is_silent
                    timeout_start = time()
                end

                sleep(wait_time)
                print_in -= 1

                if print_in <= 0 && verbose
                    print(".")
                    print_in = print_interval
                end
            end

            verbose && println()
            verbose &&
                @info("$name completed in $(round(time() - tstart, digits=1)) seconds")
        catch err
            @error "Error while running $(name) with timeout." error = err
        finally
            errstr, outstr = readstr_buffer.((out_io, err_io))
            isempty(outstr) || println(io, outstr)
            isempty(errstr) || println(io, errstr)

            flush(io)
            if log isa String && !logfallback
                close(io)
            end
        end
    end
    return process, task
end

function readstr_buffer(x::IOStream)
    return read(x, String)
end

function readstr_buffer(x::IOBuffer)
    return String(take!(x))
end

function get_pgid(pid::Int32)
    out = try
        readchomp(`ps -o pgid= -p $pid`)
    catch ex
        @warn("Failed to fetch pgid", exception = (ex, catch_backtrace()))
        nothing
    end
    isnothing(out) && return nothing
    return parse(Int32, strip(out))
end

function kill_pg(p::Base.Process, pgid, force = false)
    if isnothing(pgid)
        @warn "No process group found for $p"
        kill(p, force ? Base.SIGKILL : Base.SIGTERM)
    else
        kill_process_group(pgid, force)
    end
end

function kill_process_group(pgid::Int32, force)
    type = force ? "KILL" : "TERM"
    # Fails if the last process of the group has exited in the meantime.
    run(ignorestatus(pipeline(`kill -$type -- -$pgid`, stderr = devnull)))
end

process_group_running(::Nothing) = false
process_group_running(pgid::Int32) = success(pipeline(`kill -0 -- -$pgid`, stderr = devnull))
