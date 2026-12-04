# fibrewatch

A cooperative, single-threaded **fiber runtime** for Zig (ASP Task B), plus a Gatus-style **uptime monitor** built on it that checks websites and systemd units.
<!-- I was informed too late that I did not actually need to make this quite so complex for myself. -->
**Author:** Seth Bennett 23037454
## Build and run

On csctcloud (Zig 0.18.0-dev.738), from this folder. Each line can be copied on its own:

```sh
zig version                       # 0.18.0-dev.738+ae9a8acc7 on csctcloud
zig build                         # all examples + uptime -> zig-out/bin
zig build test --summary all      # unit tests (offline)
zig build task1_getset            # a message / a message
zig build task1_stacks            # you called foo / you called goo
zig build task2_fiber_class       # you called foo (the Fiber class, no scheduler yet)
zig build task2_getcontext_loop   # fiber 1 / fiber 2 (the brief's get_context scheduler loop)
zig build task2_fibers            # fiber 1 / fiber 2
zig build task2_data              # fiber 1: 10 / fiber 2: 11
zig build task3_yield             # fiber 1 before / fiber 2 / fiber 1 after
zig build task3_prodcons          # producer/consumer over a 4-slot buffer
zig build run -- --once           # the monitor: check every target once, print a table
```

The context switch comes from `ct_lib/context.s`, assembled into the build. To link the provided static library instead:

```sh
zig build -Dcontext=system                                        # links /opt/asp/lib/libcontext.a
zig build -Dcontext=system -Dcontext-lib-path=/path/to/libcontext.a   # if the library lives elsewhere
```

Other options: `zig build test -Dnet-tests=true` adds tests that need the internet. Fallbacks: `make` and `make test` (plain `zig build-exe` / `zig test` calls, no build.zig), or with Nix, `nix build` and `nix develop`.

## Monitor

`uptime` checks websites and systemd units and shows the results on a status page.

```sh
zig build run -- --once                        # check every target once, print a table, exit
zig build run -- --targets examples/targets.txt --interval 30 --port 8080
zig build run -- --help
```

`--once` with the example targets:

![--once output: five targets up](docs/once.png)

Targets file: one target per line, and `#` starts a comment (inline comments work too).

| Line                             | Meaning                                                                               |
| -------------------------------- | ------------------------------------------------------------------------------------- |
| `github.com`                     | `https://github.com/`, port 443                                                       |
| `http://example.org:8080/health` | scheme, port and path as written                                                      |
| `systemd:sshd`                   | the unit `sshd.service` (`.service` is added when there's no unit suffix)             |
| `systemd-user:demo`              | the unit `demo.service` of your own user manager (`systemctl --user`), no root needed |

A site is up when it answers 2xx or 3xx within `--timeout` (default 10 s). A unit is up when its `ActiveState` is `active`. HTTPS certificates are checked against the system CA bundle; `--insecure` skips the chain check.

```mermaid
sequenceDiagram
    participant S as Scheduler (doIt)
    participant C as Check fiber (checkLoop)
    participant R as Reactor (pollOnce)
    participant K as Kernel
    S->>C: swap_context (run)
    C->>K: read /etc/resolv.conf, then UDP DNS query (sendto)
    C->>R: waitFdTimeout(udp, readable, deadline): fd + timer registered
    C-->>S: park (swap_context back, not re-queued)
    S->>S: run other ready fibers
    S->>R: queue empty: pollOnce
    R->>K: poll(all waiting fds, timeout = nearest timer)
    K-->>R: udp readable
    R->>R: remove C's fd + timer registrations
    R->>S: wake(C): push to back of run queue
    S->>C: swap_context (resume inside waitFdTimeout)
    C->>K: recvfrom, decode A record
    C->>K: connect (EINPROGRESS), park until writable, getsockopt(SO_ERROR)
    C->>K: TLS handshake: every EAGAIN parks the fiber
    C->>K: GET request, read status line
    C->>C: history.push(sample)
    C->>R: sleep(interval - elapsed): timer only, park
    Note over C,R: if the timer fires before the fd, waitFdTimeout returns error.Timeout and the reason is "timeout"
```

Two ways to run:
- `--once` runs the checks one after another without fibers, blocking in `poll(2)` (`io.use_fibers = false`), prints a table and exits.
- The normal mode runs one fiber per target plus a fiber for the web server, all on one thread: the status page is at `/` and the same data as JSON at `/api/status`. While one check waits for the network, the others and the page keep going.

The status page after about 90 seconds with `--interval 1` (each bar is one check, newest on the right). The process had one thread and used about 4.5 MB.

![The status page: five targets, each with a bar of recent checks, uptime, average latency and detail](docs/status-page.png)

The status page, all five targets currently up, with history showing down and up checks. The page reloads every 5 s, so a change shows within about 5–10 s. Targets 3 and 4 test services that were started and stopped twice, target 2 reaches a site accessible only over VPN, when the VPN was re-enabled there was a single check where all the remote sites were unreachable while the VPN was restarting.

Tests: `zig build test` runs offline, using socketpairs, loopback listeners and forked fake DNS and HTTP servers. `zig build test -Dnet-tests=true` adds real DNS and HTTPS checks against example.com.

## Deploying on NixOS

The flake provides a NixOS module, `services.fibrewatch` (`nix/module.nix`). It runs the monitor as a hardened service: a throwaway user (`DynamicUser`), read-only system, no capabilities, `systemd-analyze security` exposure 1.2 ("OK"). systemd targets still work, because `systemctl show` only needs read access over D-Bus. The module is x86_64-linux only, since the context switch is x86-64 assembly.

In the host's flake:

```nix
{
  inputs.fibrewatch.url = "git+ssh://git@github.com/SethBennett2523/Advanced-Systems-Programming?dir=taskB-Assignment";
  # inputs.fibrewatch.inputs.nixpkgs.follows = "nixpkgs";   # optional

  outputs = { nixpkgs, fibrewatch, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        fibrewatch.nixosModules.default
        {
          services.fibrewatch = {
            enable = true;
            targets = [ "github.com" "https://example.org/health" "systemd:sshd" ];
            interval = 30;       # seconds
            timeout = 10;        # seconds
            port = 8080;         # status page on every address
            openFirewall = true;
          };
        }
      ];
    };
  };
}
```

Other options: `history` (1–90 samples in the bar), `insecure` (skip certificate verification), `extraArgs`, `package`. The page is at `http://host:8080/`, and the JSON at `/api/status`.

Checks: `nix flake check` evaluates the module and runs `checks.x86_64-linux.module-vm`. That boots a NixOS VM with the service and confirms from `/api/status` that `systemd:dbus` is up, that a missing unit is down with "not found", and that an HTTP check of the page itself is up.

## Task 1: context switching

**What:** use the provided context library (`ct_lib/context.s`) to jump around inside a function, then to run functions on stacks of their own.

```sh
zig build task1_getset     # a message / a message
zig build task1_stacks     # you called foo / you called goo
```

- `examples/task1_getset.zig` follows the brief's pseudo code. `get_context` saves the return address (`rip`), the stack pointer and the saved registers into a `Context`. `set_context` loads them back and jumps to that `rip`, so `get_context` appears to return a second time. `x` is `volatile` so its new value is read from memory after that second return. Without `volatile`, a ReleaseFast build prints "a message" forever, because the compiler keeps `x` in a register that `set_context` restores to 0. A Debug build happens to work either way.
- `Fiber.initialStackPointer` (`src/fiber/Fiber.zig`) works out where `rsp` starts on a new stack: top of the stack, aligned down to 16, minus the 128-byte red zone, minus 8. The last 8 is because a function expects to be entered by `call`, which pushes an 8-byte return address, so at its first instruction `(rsp + 8) % 16 == 0`. `set_context` enters by `push rip; ret` instead, leaving `rsp` exactly where we put it, so we leave room for that address ourselves. If you get it wrong, SSE instructions such as `movaps` crash.
- `examples/task1_stacks.zig` gives `foo` and `goo` a 4096-byte stack each, as in the brief's pseudo code, and starts `foo` with `set_context`. `foo` can't return, because nothing called it and there is no return address on its stack, so it switches to `goo`, and `goo` exits the process.

**Interesting variants of set/get_context** (the brief's open question):
- **A loop without a loop statement:** `task1_getset` is one. `get_context` marks the top and `set_context` jumps back, which is a `goto` that can cross function boundaries.
- **Retrying a failed operation:** save a context before an attempt; on failure, change a (volatile) counter and `set_context` back to try again, giving up after N tries.
- **A primitive exception:** save a context in an outer function, and from deep inside nested calls `set_context` to it. This skips every frame in between, like C's `setjmp`/`longjmp` or a `throw`. Nothing in the skipped frames gets to clean up (no `defer`, no freeing), which is why real exceptions unwind instead.
- **Re-entering an earlier frame, and why it's dangerous:** a saved context holds a stack pointer, not a copy of the stack. If the function that called `get_context` has already returned, its frame has been reused by later calls, and jumping back lands in garbage. `set_context` is only safe into a frame that is still live, or onto a stack of its own (`task1_stacks` and every fiber).
- **Coroutines:** two contexts on two stacks switching back and forth is exactly what fibers are (Task 2 and Task 3).

## Task 2: fibers and a scheduler

**What:** a `Fiber` type (stack, saved context, entry function, data pointer) and a round-robin scheduler with the brief's API: `spawn`, `do_it`, `fiber_exit`, `get_data`, `yield`. Both spellings work: the Zig-style `doIt`/`fiberExit`/`getData`, and the brief's `fiber.do_it`/`fiber.fiber_exit`/`fiber.get_data`, which are the same functions (a test checks this). There is also a typed `getDataAs(T)`.

```sh
zig build task2_fiber_class       # you called foo
zig build task2_getcontext_loop   # fiber 1 / fiber 2
zig build task2_fibers            # fiber 1 / fiber 2
zig build task2_data              # fiber 1: 10 / fiber 2: 11
```

- **The first step, the Fiber class on its own** (`task2_fiber_class`): the Task 1 foo example reworked as the brief says. Create a `Fiber` with `foo`, take its context with `getContext()`, and `set_context` to it. The class does the Task 1 stack work (allocation, alignment, rip and rsp).

- **Stacks** (`Fiber.init`): `mmap`ed, with the lowest page made `PROT_NONE` as a guard page. Stacks grow down, so an overflow hits the guard page and segfaults at once instead of overwriting other memory. This caught two real bugs while building: 16 KiB was too small for a Debug-build test, and 256 KiB too small for the monitor's TLS handshake. The default is now 64 KiB, and monitor checks use 1 MiB. `mmap` only backs the pages that are touched, so a large stack costs nothing until it is used.
- **The trampoline** (`root.zig`): every fiber's `rip` starts at `trampoline`, not at the user function. It calls the function and then `fiberExit()`, so a fiber that simply returns is safe. The brief says returning is undefined.
- **The scheduler loop** (`Scheduler.doIt`): pop the next ready fiber and `swap_context` into it. When the fiber yields, exits or parks, it switches back to the scheduler's saved context and the loop carries on. A finished fiber that the scheduler allocated is freed then, because we are back on the scheduler's own stack: a fiber can't free the stack it is running on.
- **The brief's version of the loop** (`task2_getcontext_loop`): `do_it` calls `get_context(&context_)` at the top, then pops a fiber and `set_context`s into it; `fiber_exit` does `set_context(&context_)`, so control comes out of that `get_context` again and the next fiber is popped. The example implements exactly that and prints "fiber 1 / fiber 2". It works because everything that changes between the two returns (the queue and the current fiber) lives in global memory, which the compiler must reload after an extern call.
- **Why the library uses `swap_context` instead:** `swap_context` saves "where I am" and jumps in one step, so no function ever returns twice and no local variable in the scheduler can go stale. With `get_context`, any local that changes between the two returns has the `volatile` problem from Task 1. It also gives `yield` for free: a yielding fiber `swap_context`s back to the scheduler, and later the scheduler `swap_context`s into it, returning from its `yield` call.
- **Why one global scheduler** (`root.s`): a fiber body takes no parameters, but `fiberExit`, `yield` and `getData` need to find the scheduler. There is one thread, so one scheduler.
- **The run queue** is `Deque(*Fiber)`, a generic ring buffer whose capacity is a power of two, so wrapping is a bit mask. `spawnTyped(T, func, ptr)` generates a wrapper at compile time, so fiber bodies receive a typed `*T` instead of casting `?*anyopaque`.

```mermaid
stateDiagram-v2
    [*] --> ready: spawn / spawnFiber (pushBack)
    ready --> running: run() (popFront, swap_context in)
    running --> ready: yield() (pushBack, swap_context out)
    running --> waiting: park() (waitFd / waitFdTimeout / sleep)
    waiting --> ready: Reactor.pollOnce -> wake() (pushBack)
    running --> done: fiberExit() (set_context out)
    done --> [*]: run() frees it if owned
```

## Task 3: yield

**What:** `yield()` puts the running fiber at the back of the run queue and switches to the scheduler. It resumes after every other ready fiber has had a turn.

```sh
zig build task3_yield      # fiber 1 before / fiber 2 / fiber 1 after
zig build task3_prodcons   # a producer and a consumer sharing a 4-slot buffer
```

`task3_prodcons` passes a shared bounded buffer to both fibers with `spawnTyped`. The producer yields when the buffer is full, and the consumer yields when it is empty. Its output is always the same (produced 0–3, consumed 0–3, produced 4–7, …), because scheduling is cooperative: a fiber only gives up the CPU by calling `yield`, so no locks are needed around the buffer.

## Extension: the reactor (waiting without blocking)

For the monitor, fibers must wait for sockets and timers without blocking the only thread.

- `fiber.waitFd(fd, .readable)`, `fiber.sleep(ns)` and `fiber.waitFdTimeout(fd, interest, deadline)` register the current fiber with the reactor and **park** it: it switches to the scheduler without going back on the run queue.
- When the run queue is empty, `doIt` calls `Reactor.pollOnce`. That is a single `poll(2)` over every waiting fd, with a timeout until the nearest timer. Every fiber whose fd is ready or whose timer has expired goes back on the queue.
- With `waitFdTimeout`, a fiber is registered for both an fd and a timer. The first one to fire wakes it, and the reactor then removes the other, so it is woken exactly once. `Fiber.timed_out` says which one it was.
- `doIt` returns only when nothing is ready and nothing is waiting.

## Testing and reflection

| Command                           | Result                                                                                                 |
| --------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `zig build test --summary all`    | 71/73 passed, 2 skipped. Fiber library 17/17; monitor 54/56, where the 2 skips are the internet tests. |
| `zig build test -Dnet-tests=true` | 73/73 passed: real DNS, an NXDOMAIN, and HTTPS with certificate verification against example.com.      |
| `make test` (no build.zig)        | fiber: all 17 passed; monitor: 54 passed, 2 skipped                                                    |
| each `zig build task…`            | prints exactly the brief's expected output                                                             |

What the tests cover:
- Fiber library: stack pointer alignment and the guard-page layout; Deque as a queue, as a stack, and across wrap-around while growing; spawn order; spawning from inside a fiber; an explicit `fiberExit`; caller-owned versus scheduler-owned fibers; yield interleaving ("abcde"); timers sleeping 30/10/20 ms waking in deadline order, and concurrently (about 30 ms in total, not 60); a pipe waking a waiting fiber; the timeout path, including that nothing is left registered afterwards; and that the brief's snake_case names are the same functions.
- Leaks: the scheduler tests use `std.testing.allocator`, which fails a test that leaks a `Fiber`.
- Monitor: every module offline, using socketpairs, loopback listeners, and DNS and HTTP servers forked inside the test.

Reflection:
- The guard page earned its keep. Both stack-size bugs showed up as an immediate segfault in the guard page, not as corrupted data somewhere else.
- One lesson: a crash inside a fiber can make the test runner hang instead of failing, because its crash handler runs on the broken stack. Running the test binary directly with a `timeout` found it quickly.
- The skeleton's Reactor test said the 30/10/20 ms sleepers would log "213". The right order is "231": the 10 ms fiber is the second one spawned, then the 20 ms one, then the 30 ms one.

Zig versions: everything above was run on csctcloud's version of zig (**0.18.0-dev.738+ae9a8acc7** zig-overlay `master-2026-10-27`): build, the 73 tests (71 offline), all eight examples, `--once`, `make test`, and `-Dcontext=system` linked against a `libcontext.a` built from `ct_lib/context.s`. It was also run on 0.18.0-dev.1165 (the flake's dev shell). No version-specific code was needed.

## Limitations

- **x86-64 Linux only:** the context switch is x86-64 assembly. ARM would need its own `context.s`.
- **History lives in memory:** a restart starts with empty bars.
- **Check types:** HTTP(S) and systemd units only, one `--interval` for all targets, and no alerting.
- **The sd-bus backend** (`-Dsdbus=true`) is declared but not written; the default `systemctl` backend is used.
- **Cooperative only:** a fiber that never waits or yields holds up the others.

---

# Viva

The demo in the order I'll show it. Each part has the commands to run, what should appear, and the points to explain. Run everything from `taskB-Assignment/` inside `nix develop` (on csctcloud, just `zig`).

## 1. It builds and the tests pass

```sh
zig version                    # 0.18.0-dev.738+ae9a8acc7 on csctcloud
zig build                      # every example + uptime
zig build test --summary all   # 71/73 passed, 2 skipped (the tests that need the internet)
```

- Two test binaries: the fiber library (17 tests) and the monitor (56, 2 opt-in with `-Dnet-tests=true`).
- The scheduler tests use `std.testing.allocator`, which fails a test if a fiber is leaked, so freeing finished fibers is tested too.

## 2. Task 1: get_context / set_context

```sh
zig build task1_getset    # a message
                          # a message
zig build task1_stacks    # you called foo
                          # you called goo
```

- **What `get_context` saves** (`ct_lib/context.s`): the return address as `rip`, the stack pointer as it will be after the return (`rsp`), and the six callee-saved registers `rbx, rbp, r12–r15`. The System V ABI says a function must preserve exactly those; everything else the caller already treats as lost.
- **Why it "returns twice":** `set_context` loads that `rsp`, pushes the saved `rip` and `ret`s to it, so execution comes out of the original `get_context` call again.
- **Why `x` is `volatile`:** the compiler doesn't know an extern function can return twice. It may keep `x` in a callee-saved register, which `set_context` restores to 0, so the `if` would be true forever.
  - Live: delete `volatile` in `examples/task1_getset.zig`, then `zig build -Doptimize=ReleaseFast task1_getset` loops forever (Ctrl+C). Debug happens to work. Undo with `git restore examples/task1_getset.zig`.
- **The new stack** (`Fiber.initialStackPointer`): the top of the array, `& ~15` (16-byte alignment), `- 128` (the red zone), `- 8`. The `- 8` is because a function expects to be entered by `call`, which pushes an 8-byte return address, so at its first instruction `(rsp + 8) % 16 == 0`. `set_context` enters with `push; ret`, so we leave that gap ourselves. Without it, SSE instructions like `movaps` can crash.
- **Why foo can't return:** nothing `call`ed it, so there is no return address on its stack. foo hands over to goo with `set_context`, and goo ends the process.

## 3. Task 2: fibers and the scheduler

```sh
zig build task2_fiber_class       # you called foo
zig build task2_fibers            # fiber 1 / fiber 2
zig build task2_data              # fiber 1: 10 / fiber 2: 11
zig build task2_getcontext_loop   # fiber 1 / fiber 2 (the brief's loop, literally)
```

- **A fiber** (`src/fiber/Fiber.zig`): its own stack, a saved context, the function to run, a data pointer and a state (ready, running, waiting, done).
- **The stack:** `mmap`ed, with the lowest page `mprotect`ed to `PROT_NONE` as a **guard page**. Stacks grow down, so an overflow segfaults immediately instead of corrupting memory. It caught two real bugs (16 KiB too small in a Debug test, 256 KiB too small for TLS).
- **The trampoline** (`src/fiber/root.zig`): every fiber starts there, not in its own function. It calls the function and then `fiberExit()`, so a fiber that just returns is still safe.
- **`doIt`** (`src/fiber/Scheduler.zig`): pop the next fiber and `swap_context` into it. When it yields, waits or exits, it switches back and the loop carries on. It returns when nothing is ready and nothing is waiting.
- **Freeing a finished fiber:** done by the scheduler after switching back, on its own stack. A fiber can't free the stack it's running on.
- **`swap_context` vs the brief's `get_context` loop:** `task2_getcontext_loop` does it the brief's way and works, because the queue is global. The library uses `swap_context` because it saves and jumps in one call, so nothing returns twice: no `volatile` problems in the scheduler.
- **Why the scheduler `s` is global:** a fiber body takes no parameters, but `fiber_exit`, `yield` and `get_data` must find the scheduler. One thread, so one scheduler.
- **`get_data`:** returns the pointer passed to `spawn`. `task2_data` passes `&d` to both fibers, so fiber 2 sees fiber 1's `+1`.

## 4. Task 3: yield

```sh
zig build task3_yield      # fiber 1 before / fiber 2 / fiber 1 after
zig build task3_prodcons   # produced 0-3, consumed 0-3, produced 4-7, ... done
```

- **`yield`:** put the current fiber at the back of the queue, then `swap_context` to the scheduler. When it reaches the front again, that `swap_context` returns and the fiber carries on after `yield()`.
- **Producer/consumer:** they share a 4-slot buffer through `get_data` (`spawnTyped`). Each yields when it can't make progress (full or empty). No locks are needed: one thread, and a fiber only loses the CPU when it calls `yield`.

## 5. Extension: the uptime monitor on fibers

```sh
zig build run -- --once                                                # one check of each target, as a table
zig build run -- --targets demo/demo-targets.txt --interval 5          # live; leave running
```

Open <http://localhost:8080/> (the JSON is at <http://localhost:8080/api/status>). In another terminal:

```sh
ps -L -p $(pgrep uptime)    # one thread
```

- **One fiber per target, plus one for the web server, plus one per browser request:** all on one OS thread.
- **Waiting without blocking:** every socket wait goes through `io.waitFd`. In fiber mode it **parks** the fiber: it is taken off the queue and registered with the reactor.
- **The reactor** (`src/fiber/Reactor.zig`): when no fiber is ready, `doIt` calls `pollOnce`, which is one `poll()` on every waiting socket, timed to wake for the nearest `sleep`. Ready fibers go back on the queue.
- **`waitFdTimeout`:** registers a socket and a timer; whichever fires first wakes the fiber, and the other is removed.
- **TLS on fibers:** `std.crypto.tls` reads through our socket adapter; when the socket isn't ready, the adapter parks the fiber, and TLS never knows.
- **`--once`** runs the same checks without fibers, blocking in `poll()`, one after another.

## 6. Making things go red and green

The page reloads every 5 s, so a change shows within about 5–10 s.

```sh
demo/demo-service-start.sh                      # 127.0.0.1:8099 and systemd-user:fibrewatch-demo go green
demo/demo-service-stop.sh                       # both red: "refused" and "inactive"
demo/demo-service-start.sh                      # green again
systemctl --user kill -s KILL fibrewatch-demo   # a crash: "refused" and "failed"
demo/demo-service-start.sh                      # green again
demo/demo-service-remove.sh                     # afterwards: stop it and delete its unit file
```

- The demo service is a tiny web server (`python3 -m http.server`) run as a systemd **user** unit, so it needs no root. fibrewatch checks it with `systemctl --user show`.
- **The VPN-only site** (only away from home; at home the LAN reaches it anyway):

```sh
sudo wg-home down    # status.s2523.com goes red: "no such host" (the name only exists inside the home network)
sudo wg-home up      # green again
sudo wg-home auto    # back to normal afterwards
```

  This works because fibrewatch re-reads `/etc/resolv.conf` on every lookup, and the VPN changes which DNS server is in it.


## Planned Extensions

* Port for ARM64 to run on a Raspberry Pi
* More kinds of check
