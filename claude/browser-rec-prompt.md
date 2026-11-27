After each Chrome DevTools `new_page`, call `screencast_start` with that explicit `pageId` and omit `filePath`. Record only pages you opened yourself.
Call `screencast_stop` with each recorded `pageId` before closing its tab or reporting your result. Call Playwright `browser_close` when you finish so its WebMs finalize.
