import sys
from pathlib import Path

script = Path(sys.argv[1])
arch = sys.argv[2]
libs = sys.argv[3:]
text = script.read_text()
anchor = '    PROJECT_DIR="$(framework_project_dir "$ROOT_DIR" "$LIB")"\n'
destination = "-destination 'generic/platform=macOS'"
if anchor not in text or text.count(destination) != 1:
    sys.exit("configure_frameworks.sh layout changed; cannot limit architectures")
condition = " || ".join(f'[ "$LIB" = "{lib}" ]' for lib in libs)
text = text.replace(anchor, anchor + f'    NATIVE_ARCH_ARGS=""\n    if {condition}; then\n        NATIVE_ARCH_ARGS="ARCHS={arch} ONLY_ACTIVE_ARCH=NO"\n    fi\n')
text = text.replace(destination, destination + " $NATIVE_ARCH_ARGS")
script.write_text(text)
