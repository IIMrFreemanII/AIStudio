import users


def line(user_id):
    return "user: %s" % users.get_usr(user_id)
