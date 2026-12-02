/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.tilix.terminal.procinfo;

import core.sys.posix.sys.types : pid_t;

import std.algorithm;
import std.array;
import std.conv;
import std.file;
import std.format;
import std.string;

/**
 * The fields of a process that the terminal needs, read from /proc on Linux
 * and from libproc on macOS.
 */
struct ProcStat {
    string name;
    pid_t ppid;
    pid_t pgrp;
    pid_t session;
    /// Controlling terminal device, 0 when there is none
    long tty;
    /// Foreground process group of the controlling terminal
    pid_t tpgid;
}

version (linux) {

    /**
     * Returns false if the process does not exist or cannot be read.
     */
    bool readProcStat(pid_t pid, out ProcStat stat) {
        try {
            return parseProcStat(to!string(cast(char[]) read(format("/proc/%d/stat", pid))), stat);
        } catch (FileException) {
            return false;
        }
    }

    bool pidExists(pid_t pid) {
        return exists(format("/proc/%d", pid));
    }

    pid_t[] allPids() {
        return dirEntries("/proc", SpanMode.shallow, false)
            .map!(a => a.name[a.name.lastIndexOf('/') + 1 .. $])
            .filter!(a => a.isNumeric)
            .map!(a => to!pid_t(a))
            .array;
    }

    string[] processArgv(pid_t pid) {
        try {
            return splitNul(cast(char[]) read(format("/proc/%d/cmdline", pid)));
        } catch (FileException) {
            return [];
        }
    }

    string[string] processEnviron(pid_t pid) {
        try {
            return parseEnviron(splitNul(cast(char[]) read(format("/proc/%d/environ", pid))));
        } catch (FileException) {
            return null;
        }
    }

    string processCwd(pid_t pid) {
        try {
            return readLink(format("/proc/%d/cwd", pid));
        } catch (FileException) {
            return null;
        }
    }

    /**
     * The paths of the files the process has open.
     */
    string[] processOpenFiles(pid_t pid) {
        string[] result;
        try {
            foreach (entry; dirEntries(format("/proc/%d/fd", pid), SpanMode.shallow, false)) {
                try {
                    result ~= readLink(entry.name);
                } catch (FileException) {
                    // fd closed while iterating
                }
            }
        } catch (FileException) {
            return [];
        }
        return result;
    }

    /**
     * Parses /proc/<pid>/stat. The name is in parentheses and may itself
     * contain spaces and parentheses.
     */
    bool parseProcStat(string data, out ProcStat stat) {
        auto lpar = data.indexOf('(');
        auto rpar = data.lastIndexOf(')');
        if (lpar < 0 || rpar < lpar || rpar + 2 > data.length) return false;
        string[] fields = data[rpar + 2 .. $].split;
        if (fields.length < 6) return false;
        try {
            stat.name = data[lpar + 1 .. rpar];
            stat.ppid = to!pid_t(fields[1]);
            stat.pgrp = to!pid_t(fields[2]);
            stat.session = to!pid_t(fields[3]);
            stat.tty = to!long(fields[4]);
            stat.tpgid = to!pid_t(fields[5]);
        } catch (ConvException) {
            return false;
        }
        return true;
    }

    unittest {
        ProcStat stat;
        assert(parseProcStat("1234 (my (odd) prog) S 1 1234 1200 34817 1234 4194304", stat));
        assert(stat.name == "my (odd) prog" && stat.ppid == 1 && stat.pgrp == 1234);
        assert(stat.session == 1200 && stat.tty == 34817 && stat.tpgid == 1234);
        assert(!parseProcStat("garbage", stat));
    }

} else version (OSX) {

    import core.sys.posix.unistd : getsid;

    private extern (C) nothrow @nogc {
        int proc_listallpids(void* buffer, int buffersize);
        int proc_pidinfo(int pid, int flavor, ulong arg, void* buffer, int buffersize);
        int proc_pidfdinfo(int pid, int fd, int flavor, void* buffer, int buffersize);
        int sysctl(int* name, uint namelen, void* oldp, size_t* oldlenp, void* newp, size_t newlen);
    }

    private enum {
        PROC_PIDLISTFDS = 1,
        PROC_PIDTBSDINFO = 3,
        PROC_PIDVNODEPATHINFO = 9,
        PROC_PIDFDVNODEPATHINFO = 2,
        PROX_FDTYPE_VNODE = 1,
        CTL_KERN = 1,
        KERN_ARGMAX = 8,
        KERN_PROCARGS2 = 49,
        MAXCOMLEN = 16,
        MAXPATHLEN = 1024,
        NODEV = uint.max,
    }

    // Layouts from <sys/proc_info.h>
    private struct proc_bsdinfo {
        uint pbi_flags, pbi_status, pbi_xstatus, pbi_pid, pbi_ppid;
        uint pbi_uid, pbi_gid, pbi_ruid, pbi_rgid, pbi_svuid, pbi_svgid;
        uint rfu_1;
        char[MAXCOMLEN] pbi_comm;
        char[2 * MAXCOMLEN] pbi_name;
        uint pbi_nfiles, pbi_pgid, pbi_pjobc, e_tdev, e_tpgid;
        int pbi_nice;
        ulong pbi_start_tvsec, pbi_start_tvusec;
    }
    static assert(proc_bsdinfo.sizeof == 136);

    private struct vinfo_stat {
        uint vst_dev;
        ushort vst_mode, vst_nlink;
        ulong vst_ino;
        uint vst_uid, vst_gid;
        long vst_atime, vst_atimensec, vst_mtime, vst_mtimensec, vst_ctime, vst_ctimensec;
        long vst_birthtime, vst_birthtimensec, vst_size, vst_blocks;
        int vst_blksize;
        uint vst_flags, vst_gen, vst_rdev;
        long[2] vst_qspare;
    }
    static assert(vinfo_stat.sizeof == 136);

    private struct vnode_info {
        vinfo_stat vi_stat;
        int vi_type, vi_pad;
        int[2] vi_fsid;
    }

    private struct vnode_info_path {
        vnode_info vip_vi;
        char[MAXPATHLEN] vip_path;
    }
    static assert(vnode_info_path.sizeof == 1176);

    private struct proc_vnodepathinfo {
        vnode_info_path pvi_cdir, pvi_rdir;
    }

    private struct proc_fdinfo {
        int proc_fd;
        uint proc_fdtype;
    }

    private struct proc_fileinfo {
        uint fi_openflags, fi_status;
        long fi_offset;
        int fi_type;
        uint fi_guardflags;
    }

    private struct vnode_fdinfowithpath {
        proc_fileinfo pfi;
        vnode_info_path pvip;
    }
    static assert(vnode_fdinfowithpath.sizeof == 1200);

    bool readProcStat(pid_t pid, out ProcStat stat) {
        proc_bsdinfo info;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, info.sizeof) != info.sizeof) return false;
        stat.name = fromCString(info.pbi_name[]);
        if (stat.name.length == 0) stat.name = fromCString(info.pbi_comm[]);
        stat.ppid = info.pbi_ppid;
        stat.pgrp = info.pbi_pgid;
        stat.session = getsid(pid);
        stat.tty = info.e_tdev == NODEV ? 0 : info.e_tdev;
        stat.tpgid = info.e_tpgid;
        return true;
    }

    bool pidExists(pid_t pid) {
        proc_bsdinfo info;
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, info.sizeof) == info.sizeof;
    }

    pid_t[] allPids() {
        int count = proc_listallpids(null, 0);
        if (count <= 0) return [];
        auto pids = new pid_t[count + 64];
        count = proc_listallpids(pids.ptr, cast(int) (pids.length * pid_t.sizeof));
        return count > 0 ? pids[0 .. count].filter!(p => p > 0).array : [];
    }

    string[] processArgv(pid_t pid) {
        string[] argv, env;
        return readProcArgs(pid, argv, env) ? argv : [];
    }

    string[string] processEnviron(pid_t pid) {
        string[] argv, env;
        return readProcArgs(pid, argv, env) ? parseEnviron(env) : null;
    }

    string processCwd(pid_t pid) {
        proc_vnodepathinfo info;
        if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, info.sizeof) != info.sizeof) return null;
        string path = fromCString(info.pvi_cdir.vip_path[]);
        return path.length > 0 ? path : null;
    }

    string[] processOpenFiles(pid_t pid) {
        int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, null, 0);
        if (size <= 0) return [];
        auto fds = new proc_fdinfo[size / proc_fdinfo.sizeof + 16];
        size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds.ptr, cast(int) (fds.length * proc_fdinfo.sizeof));
        if (size <= 0) return [];
        string[] result;
        foreach (fd; fds[0 .. size / proc_fdinfo.sizeof]) {
            if (fd.proc_fdtype != PROX_FDTYPE_VNODE) continue;
            vnode_fdinfowithpath info;
            if (proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, info.sizeof) != info.sizeof) continue;
            string path = fromCString(info.pvip.vip_path[]);
            if (path.length > 0) result ~= path;
        }
        return result;
    }

    /**
     * KERN_PROCARGS2 returns argc, the executable path, padding, then argc
     * arguments followed by the environment, all NUL terminated.
     */
    private bool readProcArgs(pid_t pid, out string[] argv, out string[] env) {
        int argmax;
        size_t len = argmax.sizeof;
        int[2] mibMax = [CTL_KERN, KERN_ARGMAX];
        if (sysctl(mibMax.ptr, 2, &argmax, &len, null, 0) != 0 || argmax <= 0) return false;
        auto buffer = new ubyte[argmax];
        len = buffer.length;
        int[3] mib = [CTL_KERN, KERN_PROCARGS2, pid];
        if (sysctl(mib.ptr, 3, buffer.ptr, &len, null, 0) != 0 || len < int.sizeof) return false;
        int argc = *cast(int*) buffer.ptr;
        auto rest = cast(char[]) buffer[int.sizeof .. len];
        auto pathEnd = rest.indexOf('\0');
        if (pathEnd < 0) return false;
        string[] strings = splitNul(rest[pathEnd .. $]);
        if (strings.length < argc) return false;
        argv = strings[0 .. argc];
        env = strings[argc .. $];
        return true;
    }

    private string fromCString(const(char)[] buffer) {
        auto end = buffer.indexOf('\0');
        return (end < 0 ? buffer : buffer[0 .. end]).idup;
    }

} else {
    static assert(false, "Process information is implemented for Linux and macOS only");
}

private string[] splitNul(const(char)[] data) {
    return to!string(data).split('\0').filter!(a => a.length > 0).array;
}

private string[string] parseEnviron(string[] entries) {
    string[string] result;
    foreach (entry; entries) {
        auto eq = entry.indexOf('=');
        if (eq > 0) result[entry[0 .. eq]] = entry[eq + 1 .. $];
    }
    return result;
}

unittest {
    import core.sys.posix.unistd : getpid, getppid;
    import std.path : buildPath, baseName;
    import std.process : environment;
    import std.stdio : File;
    import std.uuid : randomUUID;

    pid_t self = getpid();
    ProcStat stat;
    assert(readProcStat(self, stat));
    assert(stat.ppid == getppid());
    assert(stat.name.length > 0);
    assert(pidExists(self));
    assert(allPids().canFind(self));

    string[] argv = processArgv(self);
    assert(argv.length > 0 && baseName(argv[0]).length > 0);
    assert(processEnviron(self).get("PATH", null) == environment.get("PATH", null));
    assert(processCwd(self) == getcwd() || processCwd(self).endsWith(getcwd()));

    string path = buildPath(tempDir(), "terminio-procinfo-" ~ randomUUID().toString());
    auto file = File(path, "w");
    scope (exit) {
        file.close();
        std.file.remove(path);
    }
    assert(processOpenFiles(self).any!(p => p == path || p.endsWith(path[path.lastIndexOf('/') .. $])));
}
