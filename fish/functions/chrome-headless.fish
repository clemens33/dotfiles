function chrome-headless --description "Headless automation Chrome Canary on :9223: start (default), stop, status"
    # bin/chrome-headless is bin/chrome-automation under its second name: start|stop|status.
    # The signed-in Chrome Beta on :9222 is `chrome-debug`.
    command chrome-headless $argv
end
