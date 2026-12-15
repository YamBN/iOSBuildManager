#!/usr/bin/env python3
"""Buildlume CLI entry point; legacy iosbuild.py remains compatible."""
import runpy
from pathlib import Path

if __name__ == "__main__":
    runpy.run_path(str(Path(__file__).with_name("iosbuild.py")), run_name="__main__")
