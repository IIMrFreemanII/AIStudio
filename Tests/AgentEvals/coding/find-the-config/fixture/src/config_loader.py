import tomllib


def load(path):
    with open(path, "rb") as f:
        return tomllib.load(f)
