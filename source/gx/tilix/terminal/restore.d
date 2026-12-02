/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.tilix.terminal.restore;

import core.sys.posix.unistd;

import std.algorithm;
import std.array;
import std.conv;
import std.file;
import std.format;
import std.json;
import std.path;
import std.process : environment;
import std.regex;
import std.string;

/**
 * Programs that are safe to start again when a session is restored. Anything
 * else, e.g. a build or a one-off script, is deliberately not re-run.
 */
immutable string[] RESTORABLE_PROGRAMS = ["ssh", "mosh", "vim", "nvim", "vi", "nano", "less", "man", "htop", "top", "btop", "watch", "tail"];

/**
 * An AI coding CLI, restored with the session it had open. A session without
 * any message yet is restored as the plain command.
 */
struct AiTool {
    /// Executable names as they appear in /proc/<pid>/cmdline
    string[] programs;
    /// Commands to restore with, the first one found on PATH wins. Empty keeps the executable name.
    string[] commands;
    string function(pid_t pid, string[] fdTargets) findSessionId;
}

immutable AiTool[] AI_TOOLS = [
    AiTool(["agent", "cursor-agent"], [], &findCursorChatId),
    AiTool(["grok"], [], &findGrokSessionId),
    AiTool(["copilot"], [], &findCopilotSessionId),
    AiTool(["claude"], ["claude", "claude-code"], &findClaudeSessionId),
];

/**
 * Returns the command that resumes the program leading the process group pgid,
 * or null if that program should not be restored.
 */
string getRestoreCommand(pid_t pgid) {
    string[] argv = readCmdline(pgid);
    if (argv.length == 0) return null;
    string program = baseName(argv[0]);
    foreach (tool; AI_TOOLS) {
        if (tool.programs.canFind(program)) {
            string command = tool.commands.length > 0 ? firstOnPath(tool.commands) : program;
            return resumeCommand(command, tool.findSessionId(pgid, readFdTargets(pgid)));
        }
    }
    return buildRestoreCommand(argv);
}

/**
 * Builds the restore command for a program that is not an AI tool.
 */
string buildRestoreCommand(string[] argv) {
    string program = baseName(argv[0]);
    if (RESTORABLE_PROGRAMS.canFind(program)) {
        return (program ~ argv[1..$]).map!(quoteArgument).join(" ");
    }
    return null;
}

string resumeCommand(string command, string sessionId) {
    return sessionId.length > 0 ? format("%s --resume %s", command, quoteArgument(sessionId)) : command;
}

private:

enum UUID = `[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}`;

/// SHA-256 of nothing, the content hash Grok gives a session with no messages
enum EMPTY_GROK_ROOT = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

/**
 * The agent keeps its chat database open at ~/.cursor/chats/<project>/<chat id>/store.db,
 * which it creates with the first message.
 */
string findCursorChatId(pid_t pid, string[] fdTargets) {
    auto chatStore = ctRegex!(`/\.cursor/chats/[^/]+/(` ~ UUID ~ `)/store\.db$`);
    foreach (target; fdTargets) {
        auto m = matchFirst(target, chatStore);
        if (!m.empty) return m[1];
    }
    return null;
}

/**
 * Grok lists its sessions by pid in ~/.grok/active_sessions.json and holds
 * ~/.grok/agent-host/session-leases/<session id>.lock open.
 */
string findGrokSessionId(pid_t pid, string[] fdTargets) {
    auto lease = ctRegex!(`^(.*)/agent-host/session-leases/(` ~ UUID ~ `)\.lock$`);
    string grokDir;
    string[] leased;
    foreach (target; fdTargets) {
        auto m = matchFirst(target, lease);
        if (m.empty) continue;
        grokDir = m[1];
        leased ~= m[2];
    }
    if (leased.length == 0) return null;
    string sessionId = grokActiveSession(buildPath(grokDir, "active_sessions.json"), pid);
    if (!leased.canFind(sessionId)) sessionId = leased[0];
    return grokSessionHasMessages(buildPath(grokDir, "agent-host", "sessions", sessionId, "meta.json")) ? sessionId : null;
}

string grokActiveSession(string activeSessionsFile, pid_t pid) {
    try {
        string result, openedAt;
        foreach (entry; parseJSON(readText(activeSessionsFile)).array) {
            if (entry["pid"].integer != pid || entry["opened_at"].str < openedAt) continue;
            result = entry["session_id"].str;
            openedAt = entry["opened_at"].str;
        }
        return result;
    } catch (Exception) {
        return null;
    }
}

bool grokSessionHasMessages(string metaFile) {
    try {
        auto meta = parseJSON(readText(metaFile));
        auto root = "latestRootBlobIdHex" in meta;
        return root !is null && root.str != EMPTY_GROK_ROOT;
    } catch (Exception) {
        return true;
    }
}

/**
 * Copilot holds ~/.copilot/session-state/<session id>/inuse.<pid>.hold open
 * and writes events.jsonl next to it with the first message.
 */
string findCopilotSessionId(pid_t pid, string[] fdTargets) {
    auto hold = ctRegex!(`^(.*/\.copilot/session-state/(` ~ UUID ~ `))/inuse\.\d+\.hold$`);
    foreach (target; fdTargets) {
        auto m = matchFirst(target, hold);
        if (!m.empty) return exists(buildPath(m[1], "events.jsonl")) ? m[2] : null;
    }
    return null;
}

/**
 * Claude Code keeps its current session in <config dir>/sessions/<pid>.json
 * and the transcript in <config dir>/projects/<project>/<session id>.jsonl.
 * The snap's config dir is under ~/snap/claude-code/common.
 */
string findClaudeSessionId(pid_t pid, string[] fdTargets) {
    string[string] env = readEnviron(pid);
    string[] configDirs;
    if ("CLAUDE_CONFIG_DIR" in env) configDirs ~= env["CLAUDE_CONFIG_DIR"];
    if ("HOME" in env) configDirs ~= buildPath(env["HOME"], ".claude");
    configDirs ~= [expandTilde("~/.claude"), expandTilde("~/snap/claude-code/common/.claude")];
    foreach (configDir; configDirs) {
        string sessionId;
        try {
            sessionId = parseJSON(readText(buildPath(configDir, "sessions", format("%d.json", pid))))["sessionId"].str;
        } catch (Exception) {
            continue;
        }
        return claudeTranscriptExists(configDir, sessionId) ? sessionId : null;
    }
    return null;
}

bool claudeTranscriptExists(string configDir, string sessionId) {
    try {
        foreach (project; dirEntries(buildPath(configDir, "projects"), SpanMode.shallow, false)) {
            if (exists(buildPath(project.name, sessionId ~ ".jsonl"))) return true;
        }
    } catch (FileException) {
    }
    return false;
}

string firstOnPath(const(string)[] commands) {
    string[] dirs = environment.get("PATH", "").split(':');
    foreach (command; commands) {
        if (dirs.any!(dir => dir.length > 0 && exists(buildPath(dir, command)))) return command;
    }
    return commands[0];
}

string quoteArgument(string arg) {
    auto plain = ctRegex!(`^[A-Za-z0-9_@%+=:,./-]+$`);
    if (!matchFirst(arg, plain).empty) return arg;
    return "'" ~ arg.replace("'", `'\''`) ~ "'";
}

string[] readCmdline(pid_t pid) {
    try {
        string data = to!string(cast(char[]) read(format("/proc/%d/cmdline", pid)));
        return data.split('\0').filter!(a => a.length > 0).array;
    } catch (FileException) {
        return [];
    }
}

string[string] readEnviron(pid_t pid) {
    string[string] result;
    try {
        foreach (entry; to!string(cast(char[]) read(format("/proc/%d/environ", pid))).split('\0')) {
            auto eq = entry.indexOf('=');
            if (eq > 0) result[entry[0..eq]] = entry[eq + 1..$];
        }
    } catch (FileException) {
    }
    return result;
}

string[] readFdTargets(pid_t pid) {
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

unittest {
    import std.uuid : randomUUID;

    string root = buildPath(tempDir(), "terminio-restore-test-" ~ randomUUID().toString());
    scope(exit) rmdirRecurse(root);
    enum id = "d1daabb9-9063-4cd0-8d32-246d813584cd";
    enum other = "6e02a45b-f73e-461d-acc2-1d45592786de";

    assert(findCursorChatId(1, ["/dev/pts/7", "/home/me/.cursor/chats/5b60bbffea03e8c8baf0c90c9a5c027f/" ~ id ~ "/store.db"]) == id);
    assert(findCursorChatId(1, ["/dev/pts/7"]) is null);

    string grok = buildPath(root, ".grok");
    mkdirRecurse(buildPath(grok, "agent-host", "sessions", id));
    mkdirRecurse(buildPath(grok, "agent-host", "sessions", other));
    string[] leases = [buildPath(grok, "agent-host", "session-leases", id ~ ".lock"), buildPath(grok, "agent-host", "session-leases", other ~ ".lock")];
    write(buildPath(grok, "agent-host", "sessions", id, "meta.json"), `{"sessionId":"` ~ id ~ `","latestRootBlobIdHex":"8f4a"}`);
    write(buildPath(grok, "agent-host", "sessions", other, "meta.json"), `{"sessionId":"` ~ other ~ `","latestRootBlobIdHex":"` ~ EMPTY_GROK_ROOT ~ `"}`);
    assert(findGrokSessionId(42, leases) == id);
    write(buildPath(grok, "active_sessions.json"), `[{"session_id":"` ~ id ~ `","pid":7,"opened_at":"2026-12-02T14:41:58Z"},{"session_id":"` ~ other ~ `","pid":42,"opened_at":"2026-12-02T14:40:00Z"}]`);
    assert(findGrokSessionId(42, leases) is null);
    assert(findGrokSessionId(7, leases) == id);
    assert(findGrokSessionId(7, ["/dev/pts/7"]) is null);

    string copilot = buildPath(root, ".copilot", "session-state", id);
    mkdirRecurse(copilot);
    string[] holds = [buildPath(copilot, "inuse.42.hold")];
    assert(findCopilotSessionId(42, holds) is null);
    write(buildPath(copilot, "events.jsonl"), "{}\n");
    assert(findCopilotSessionId(42, holds) == id);

    string claude = buildPath(root, ".claude");
    mkdirRecurse(buildPath(claude, "projects", "-home-me-project"));
    assert(!claudeTranscriptExists(claude, id));
    write(buildPath(claude, "projects", "-home-me-project", id ~ ".jsonl"), "{}\n");
    assert(claudeTranscriptExists(claude, id));

    assert(resumeCommand("grok", id) == "grok --resume " ~ id);
    assert(resumeCommand("claude-code", null) == "claude-code");
    assert(firstOnPath(["no-such-terminio-command", "sh"]) == "sh");
    assert(buildRestoreCommand(["/usr/bin/vim", "my notes.txt"]) == "vim 'my notes.txt'");
    assert(buildRestoreCommand(["ssh", "user@host", "-p", "2222"]) == "ssh user@host -p 2222");
    assert(buildRestoreCommand(["make", "-j8"]) is null);
    assert(quoteArgument("it's") == `'it'\''s'`);
}
