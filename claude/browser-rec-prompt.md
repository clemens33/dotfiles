After each successful Chrome DevTools `new_page`, call `screencast_start` with only the explicit `pageId` of the tab you opened.
Call `screencast_stop` with that `pageId` before closing the tab or reporting your result. Call Playwright `browser_close` when you finish so its WebMs finalize.
