"""Acquire both predeclared images in one bounded isolated reservation."""
import argparse
import json
from pathlib import Path

import crossed
import interventions
import isolated
import path_run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--worker', action='store_true')
    args = parser.parse_args()
    root = args.directory.resolve()
    isolated.check_host()
    if root.exists() or not root.parent.is_dir():
        raise ValueError('expected a fresh experiment directory')
    if args.worker:
        isolated.verify()
        root.mkdir(mode=0o700)
        for image in (crossed, interventions):
            path_run.collect(root/image.NAME, image)
    else:
        isolated.check_free()
        argv = path_run.command(root)
        argv[argv.index(str(Path(path_run.__file__).resolve()))] = str(Path(__file__).resolve())
        print(json.dumps(argv))


if __name__ == '__main__':
    main()
