#!/usr/bin/python
from ansible.module_utils.basic import AnsibleModule
from ansible_collections.ansible.mysql.plugins.module_utils import fakedb


def main():
    module = AnsibleModule(
        argument_spec=dict(
            variable=dict(type="str", required=True),
            value=dict(type="str"),
            mode=dict(type="str", default="global"),
            login_user=dict(type="str"),
            login_unix_socket=dict(type="str", required=True),
            config_file=dict(type="str"),
        ),
        supports_check_mode=True,
    )
    path = module.params["login_unix_socket"]
    db = fakedb.load(path)
    if module.params["variable"] != "duckdb_cdc_enabled" or not db.get("plugin_loaded", True):
        module.fail_json(msg="Variable not available \"%s\"" % module.params["variable"])
    wanted = str(module.params["value"]).upper() in ("ON", "1", "TRUE")
    changed = wanted != bool(db.get("enabled"))
    if changed:
        fakedb.switch(db, module.params["value"])
        fakedb.save(path, db)
    module.exit_json(changed=changed, msg="ok")


if __name__ == "__main__":
    main()
