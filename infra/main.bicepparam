// Parameters for main.bicep. Identifiers come from environment variables (repository rule: committed
// files hold variable names, never identifiers). The infrastructure pipeline sets them.
using './main.bicep'

param namePrefix = readEnvironmentVariable('PLAYBOOK_NAME_PREFIX')
param authClientId = readEnvironmentVariable('PLAYBOOK_SITE_AUTH_CLIENT_ID')
param pipelinePrincipalId = readEnvironmentVariable('PLAYBOOK_PIPELINE_PRINCIPAL_ID')
param endpointSubnetId = readEnvironmentVariable('PLAYBOOK_ENDPOINT_SUBNET_ID')
param integrationSubnetId = readEnvironmentVariable('PLAYBOOK_INTEGRATION_SUBNET_ID')
param webDnsZoneId = readEnvironmentVariable('PLAYBOOK_WEB_DNS_ZONE_ID')
param searchDnsZoneId = readEnvironmentVariable('PLAYBOOK_SEARCH_DNS_ZONE_ID')
param openAiDnsZoneId = readEnvironmentVariable('PLAYBOOK_OPENAI_DNS_ZONE_ID')
param chatModelName = readEnvironmentVariable('PLAYBOOK_CHAT_MODEL_NAME')
param chatModelVersion = readEnvironmentVariable('PLAYBOOK_CHAT_MODEL_VERSION')

// Set by the pipeline from the agent's current app setting (decision D4).
param agentLiveIndexName = readEnvironmentVariable('PLAYBOOK_AGENT_LIVE_INDEX', 'playbooks-none')

param policyEffect = 'Audit'
param enableHttpLogs = false
