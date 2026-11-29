# Staged binaries

Nothing in this VNet can reach the internet, so large artefacts are staged here and
copied to the hosts by Ansible.

| File | Where it comes from |
|---|---|
| `takserver-docker-5.6-RELEASE-22.zip` | TAK Product Center |
| `applicationinsights-agent.jar` | Maven Central — `com.microsoft.azure:applicationinsights-agent:3.x`. Rename the downloaded jar to exactly this. |

Neither is committed. Fetch them on a machine with internet and drop them in before
running the playbooks.
