#!/usr/bin/env python3
"""在伪终端里运行一条命令，看到指定的文字就输入对应的回答。

用法：pty_run.py [-t 超时秒数] [-a 文字 回答]... -- 命令...
每条 -a 可以反复匹配；同一段文字写了几条时，依次回答，最后一条反复用；回答写 ^C 表示按 Ctrl+C。命令的输出原样打到标准输出，退出码同命令的退出码。
最后检查命令所在的会话里还有没有留下的进程，有就在标准错误里列出来，退出码改成 99。
"""
import os, pty, select, signal, subprocess, sys, time

args, rules, limit = sys.argv[1:], [], 60.0
while args and args[0] != "--":
    if args[0] == "-a":
        rules.append((args[1].encode(), b"\x03" if args[2] == "^C" else args[2].encode() + b"\n"))
        args = args[3:]
    elif args[0] == "-t":
        limit, args = float(args[1]), args[2:]
    else:
        sys.exit(f"unknown argument {args[0]}")
command = args[1:]

pid, fd = pty.fork()
if pid == 0:
    # 测试放在后台运行时会继承「忽略 SIGINT」，不恢复的话按 Ctrl+C 没有反应
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGQUIT, signal.SIG_DFL)
    os.execvp(command[0], command)
buffer, status, deadline = b"", None, time.time() + limit
while True:
    if select.select([fd], [], [], 0.1)[0]:
        try:
            data = os.read(fd, 65536)
        except OSError:
            data = b""
        if data:
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            buffer += data
            while True:  # 按出现的先后回答；答过的部分不再匹配
                hits = [(buffer.find(p), i) for i, (p, a) in enumerate(rules) if p in buffer]
                if not hits:
                    break
                at, index = min(hits)
                pattern, answer = rules[index]
                if answer.startswith(b"$env:"):  # 密钥不写在命令行里
                    answer = os.environb[answer[5:].strip()] + b"\n"
                if any(p == pattern for p, a in rules[index + 1:]):
                    del rules[index]
                buffer = buffer[at + len(pattern):]
                time.sleep(0.1)
                os.write(fd, answer)
            continue
    done, code = os.waitpid(pid, os.WNOHANG)
    if done:
        status = os.waitstatus_to_exitcode(code)
        break
    if time.time() > deadline:
        os.killpg(pid, signal.SIGKILL)
        print("\n[pty_run] 超时", file=sys.stderr)
        status = 98
        break
time.sleep(0.5)
# 僵尸进程（状态 Z）已经结束了，只是容器的 1 号进程没有回收它，不算留下的
left = [line for line in subprocess.run(["ps", "-s", str(pid), "-o", "pid=,stat=,args="], capture_output=True, text=True)
        .stdout.splitlines() if not line.split()[1].startswith("Z")]
if left:
    print("\n[pty_run] 留下的进程：", *left, sep="\n", file=sys.stderr)
    for line in left:
        try:
            os.kill(int(line.split()[0]), signal.SIGKILL)
        except OSError:
            pass
    status = 99
sys.exit(status if status >= 0 else 128 - status)
