#lang racket/base

;; Fulcrum's MCP server, development entry: `racket scripts/mcp/server.rkt`
;; from a checkout. The server itself is app/mcp.rkt; the release builds
;; that module into the standalone `fulcrum-mcp` executable (docs/mcp.md).

(require "../../app/mcp.rkt")

(module+ main
  (run-mcp!))
