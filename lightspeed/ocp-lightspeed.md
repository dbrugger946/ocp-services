

Install Lightspeed operator

create secret for llm  

This example assumes use of redhat MaaS for LLM serving

oc apply -f yaml/external-llm-secret.yaml

oc apply -f yaml/ols-config.yaml  

oc get olsconfig cluster -o yaml  

oc get pods -n openshift-lightspeed  

oc logs deployment/lightspeed-app-server -c lightspeed-service-api -n openshift-lightspeed | grep Uvicorn  



