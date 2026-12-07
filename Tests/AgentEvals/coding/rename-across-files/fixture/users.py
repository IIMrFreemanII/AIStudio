USERS = {1: "ada", 2: "grace", 3: "linus"}


def get_usr(user_id):
    """Look a user up by id."""
    return USERS.get(user_id)


def count_users():
    return len(USERS)
