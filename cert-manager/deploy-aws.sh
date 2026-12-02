#! /usr/bin/env bash

this_dir=$(cd $(dirname ${BASH_SOURCE[0]}) && pwd)
root_dir=$(cd ${this_dir}/.. && pwd)
if [[ -e "${root_dir}/.env" ]]; then source ${root_dir}/.env; fi
if [[ -e "${this_dir}/.env" ]]; then source ${this_dir}/.env; fi

# added exports for .env vars
export AWS_ACCESS_KEY_ID
export AWS_SECRET_ACCESS_KEY
export AWS_REGION
export OPENSHIFT_PULL_SECRET
export uuid
export OPENSHIFT_CLUSTER_NAME
export OPENSHIFT_BASE_DOMAIN

source ${root_dir}/lib/kubernetes.sh
source ${root_dir}/lib/aws.sh

${this_dir}/deploy-operator.sh

# export OPENSHIFT_CLUSTER_NAME=$(get_cluster_name)
echo "INFO: setting up cert-manager for domain ${OPENSHIFT_CLUSTER_NAME}.${OPENSHIFT_BASE_DOMAIN}"

echo "INFO: finding Route53 zone ID for ${OPENSHIFT_BASE_DOMAIN}"
export ROUTE53_ZONE_ID=$(hosted_zone_id "${OPENSHIFT_BASE_DOMAIN}.")
echo "INFO: using zone ID ${ROUTE53_ZONE_ID}"

echo "INFO: prerender manifests"
# for file in $(dir ${this_dir}/aws/*.yaml.tpl); do 
for file in $(ls ${this_dir}/aws/*.yaml.tpl); do 
    echo "INFO: rendering ${file} to ${file%%'.tpl'}"
    cat "${file}" | envsubst > "${file%%'.tpl'}"
done
#for file in $(dir ${this_dir}/openshift/*.yaml.tpl); do 
for file in $(ls ${this_dir}/openshift/*.yaml.tpl); do 
    echo "INFO: rendering ${file} to ${file%%'.tpl'}"
    cat "${file}" | envsubst > "${file%%'.tpl'}"
done

echo "INFO: install issuers and certificates for AWS"
kustomize build ${this_dir}/aws | oc apply -f -

echo "INFO: install issuers and certificates for OpenShift"
kustomize build ${this_dir}/openshift | oc apply -f -

echo "INFO: create policy for cert assignment and apply to user"
${this_dir}/policy-aws.sh

kubectl patch --type=merge ingresscontrollers.operator.openshift.io default \
    --namespace openshift-ingress-operator \
    --patch-file ${this_dir}/openshift/ingresscontroller_patch.yaml

kubectl patch --type=merge apiservers.config.openshift.io cluster \
    --patch-file ${this_dir}/openshift/apiserver_patch.yaml
