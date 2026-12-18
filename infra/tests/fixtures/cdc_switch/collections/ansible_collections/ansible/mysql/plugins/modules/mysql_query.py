#!/usr/bin/python
from ansible.module_utils.basic import AnsibleModule
from ansible_collections.ansible.mysql.plugins.module_utils import fakedb


def main():
    module = AnsibleModule(
        argument_spec=dict(
            query=dict(type="raw", required=True),
            positional_args=dict(type="list", elements="raw"),
            login_user=dict(type="str"),
            login_unix_socket=dict(type="str", required=True),
            config_file=dict(type="str"),
        ),
        supports_check_mode=True,
    )
    path = module.params["login_unix_socket"]
    db = fakedb.load(path)
    try:
        rows, changed = fakedb.run(db, module.params["query"], module.params["positional_args"] or [])
    except RuntimeError as error:
        fakedb.save(path, db)
        module.fail_json(msg="Cannot execute SQL '%s': %s" % (module.params["query"], error))
    fakedb.save(path, db)
    module.exit_json(changed=changed, query_result=[rows], rowcount=[len(rows)], executed_queries=[module.params["query"]])


if __name__ == "__main__":
    main()
