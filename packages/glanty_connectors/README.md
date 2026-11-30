# glanty_connectors

Connectors an agent can watch on its own: GitHub, Google Calendar and Tasks,
Spotify, Nitter RSS, Nature Remo, and Money Forward ME (from its CSV export).

Every connector is sans-IO: it builds a request and reads the response. Nothing
here sends anything, so it is all tested without a network. `glanty_agent/watch`
is the program that drives it.
