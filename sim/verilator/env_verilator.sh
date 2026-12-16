# Verilator + Surfer environment (bash / zsh). Only needed when the tools are
# not already on PATH (e.g. installed with Homebrew). Edit the paths for your
# own installation, then: source env_verilator.sh

VERILATOR_PREFIX="<path-to-verilator>"   # e.g. /opt/verilator/5.054 (>= 5.026)
SURFER_PREFIX="<path-to-surfer>"         # e.g. /opt/surfer

export PATH="$VERILATOR_PREFIX/bin:$SURFER_PREFIX/bin:$PATH"

# An installed-prefix Verilator finds its own shared data tree
unset VERILATOR_ROOT

# Optional: a newer C++ compiler for the Verilator build (C++17 or later)
# export PATH="<path-to-gcc>/bin:$PATH"
# export LD_LIBRARY_PATH="<path-to-gcc>/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
