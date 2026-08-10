# Metabase

Our Metabase uses the Helm chart provided by [https://github.com/bcgov/nr-metabase](https://github.com/bcgov/nr-metabase). It was initially installed using the Quick Start instructions via OpenShift console.

---

## Helm upgrade via Openshift Web Console

Ensure the following are set in the template:

- `nameOverride`: pcns-metabase
- `fullnameOverride`: pcns-metabase
- `metabase.routeOverride`: pcns-metabase.apps.silver.devops.gov.bc.ca
- Remove `resources.limits` from the template
- Run the upgrade

### Post upgrade

In the `pcns-metabase` Deployment, in the Environments tab, add

- MIN_HEAP: 1200m
- MAX_HEAP: 1200m

Save then delete the pod to ensure new replica set is created for the new pod.

## Crashing

If the application is crashing Out of Memory is the most likely reason. Check for `OOMKilled` in the pod. If so then up `MAX_HEAP`.
