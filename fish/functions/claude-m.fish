function claude-m --wraps claude --description "Claude Code with additional subscription (CLAUDE_CONFIG_DIR=~/.claude-m)"
    # Plain `claude` (not `env ... claude`) so a PATH shim may intercept — a
    # private overlay's ~/.local/shims/claude injects org MCP keys scoped to
    # the launched process.
    CLAUDE_CONFIG_DIR=$HOME/.claude-m claude $argv
end
