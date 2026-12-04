function chrome-debug --description "Automation Chrome on :9222: headless by default on macOS; 'visible' to watch, 'signin' to sign in"
    # Separate-instance Chrome (own data dir) because Chrome 136+ refuses the
    # debug port on the default data dir — a mere second profile can't carry it.
    # Real signed Chrome so MIC Conditional Access works (unsigned Chromium fails).
    # Daily browsing stays in the normal Chrome, which never exposes a debug port.
    # bin/chrome-automation is the only launcher: start|headless|visible|dock|signin|stop|status.
    command chrome-automation $argv
end
