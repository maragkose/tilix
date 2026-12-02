module gx.tilix.terminal.activeprocess;

import core.sys.posix.unistd;
import core.thread;

import std.algorithm;
import std.array;
import std.conv;
import std.experimental.logger;
import std.string;

import gx.tilix.terminal.procinfo;


/**
* A stripped-down (plus extended) version of psutil's Process class.
*/
class Process {

    pid_t pid;
    ProcStat processStat;
    static Process[pid_t] processMap;
    static Process[][pid_t] sessionMap;

    this(pid_t p)
    {
        pid = p;
        processStat = readStat();
    }

    @property string name() {
        return processStat.name;
    }

    @property pid_t ppid() {
        return processStat.ppid;
    }

    ProcStat readStat() {
        ProcStat stat;
        if (!readProcStat(pid, stat)) {
            stat.name = "?";
        }
        return stat;
    }

    /**
    * Foreground process has a controlling terminal and
    * process group id == terminal process group id.
    */
    bool isForeground() {
        if (!pidExists(pid)) {
            return false;
        }
        // Need updated version.
        ProcStat current = readStat();
        return current.tty > 0 && current.pgrp == current.tpgid;
    }

    bool hasTTY() {
        return processStat.tty > 0;
    }

    /**
    * Shell PID == session ID
    */
    pid_t sessionID() {
        return processStat.session;
    }

    /**
    * Return true if this process has any foreground child process.
    * Note that `Process.sessionMap` contains foreground processes only.
    */
    bool hasForegroundChildren() {
        foreach (p; Process.sessionMap.get(sessionID(), [])) {
            if (p.ppid == pid) {
                return true;
            }
        }
        return false;
    }

    /**
    * Get all running PIDs.
    */
    static pid_t[] pids() {
        return allPids();
    }

    static bool pidExists(pid_t p) {
        return gx.tilix.terminal.procinfo.pidExists(p);
    }

    /**
    * Create `Process` object of all PIDs and store them in
    * `Process.processMap` and store foreground processes
    * in `Process.sessionMap` using session id as their key.
    */
    static void updateMap() {

        Process add(pid_t p) {
            auto proc = new Process(p);
            Process.processMap[p] = proc;
            return proc;
        }

        void remove(pid_t p) {
            Process.processMap.remove(p);
        }

        auto pids = Process.pids().sort();
        auto pmapKeys = Process.processMap.keys.sort();
        auto gonePids = setDifference(pmapKeys, pids);

        foreach(p; gonePids) {
            remove(p);
        }

        Process.processMap.rehash;
        Process proc;
        Process.sessionMap.clear;

        foreach(p; pids) {
            if (p in Process.processMap) {
                proc = Process.processMap[p]; // Cached process.
            } else if (Process.pidExists(p)) {
                proc = add(p); // New Process.
            }
            // Taking advantages of short-circuit operator `&&` using `proc.hasTTY()`
            // to reduce calling on `proc.isForeground()`.
            if (proc !is null && proc.hasTTY() && proc.isForeground()) {
                Process.sessionMap[proc.sessionID()] ~= proc;
            }
        }
    }
}


/**
 * Get active process list of all terminals.
 * `Process.sessionMap` contains foreground processes of all
 * open terminals using session id (shell PID) as their key. We are
 * iterating through all processes for each session id and trying
 * to find their active process and finally returning all active process.
 * Returning all active process is very efficient when there are too
 * many open terminals comparing to find the active process of several
 * terminals one by one.
 */
Process[pid_t] getActiveProcessList() {
    //  Update `Process.sessionMap` and `Process.processMap`.
    Process.updateMap();
    Process[pid_t] ret;
    foreach(shellChild; Process.sessionMap.byValue()) {
         // The shell process has only one foreground
         // process, so, it is an active process.
        if (shellChild.length == 1) {
            auto proc = shellChild[0];
            ret[proc.sessionID()] = proc;
        } else {
            // Probably, the last item is the active process.
            foreach_reverse(proc; shellChild) {
                // If a foreground process has no foreground
                // child process then it is an active process.
                if (!proc.hasForegroundChildren()) {
                    ret[proc.sessionID()] = proc;
                    break;
                }
            }
        }
    }
    return ret;
}
