#!/usr/bin/env python3
"""Entry point for MCP clients: `python3 /abs/path/run_server.py` (works from any cwd)."""
import sys

from legal_mcp.server import serve

if __name__ == "__main__":
    sys.exit(serve())
