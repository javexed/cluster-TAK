# Staged binaries

Nothing in this VNet can reach the internet, so large artefacts are staged here and
copied to the hosts by Ansible.

| File | Where it comes from |
|---|---|
| `takserver_5.8-RELEASE105_all.deb` | tak.gov (TAK Product Center). Must match `takserver_bundle_src` in `10-defaults.yml`. |
| `takserver-public-gpg.key` | tak.gov, as downloaded - ASCII-armored, not renamed |
| `deb_policy.pol` | tak.gov, alongside the key |
| `applicationinsights-agent.jar` | Maven Central — `com.microsoft.azure:applicationinsights-agent:3.x`. Rename the downloaded jar to exactly this. |

None of these are committed. Fetch them on a machine with internet and drop them in before
running the playbooks.
