function chrome-debug --description "Signed-in automation Chrome Beta on :9222: visible by default on macOS; 'signin' to sign in, 'stop' to stop"
    # Separate-instance Chrome (own data dir) because Chrome 136+ refuses the
    # debug port on the default data dir — a mere second profile can't carry it.
    # Real signed Chrome so MIC Conditional Access works (unsigned Chromium fails).
    # Daily browsing stays in the normal Chrome, which never exposes a debug port.
    # bin/chrome-automation is the only launcher: start|headless|visible|dock|signin|stop|status.
    # The headless Chrome Canary on :9223 is `chrome-headless`.
    command chrome-automation $argv
end
