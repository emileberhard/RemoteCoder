import importlib.machinery
import importlib.util
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]


def load_script(filename):
    path = SCRIPTS / filename
    loader = importlib.machinery.SourceFileLoader("fixture_" + path.name.replace("-", "_"), str(path))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module
