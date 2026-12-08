App wall - see ranking of longest and shortest submission, see your global ranking lol. Heavily tested changes made to the backend and engagement-focused model parser and view logic here. We can do a LOT better on view.

---

## Fork maintenance

- Fork `@blitzdev/iphone-mcp` (source: https://github.com/blitzdotdev/iPhone-mcp) under the owner's GitHub account and point Blitz's install at the fork. Fix there: (a) the server does not exit when its stdin closes, and its viewer HTTP port listens on all network interfaces (described in blitzdotdev/blitz-mac PR 31; the Blitz-side launcher fix is commit 38477a9); (b) failed taps and swipes are reported as success because the `idb shell` answer is never read (see [idb-companion.md](idb-companion.md)).
