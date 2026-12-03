# Turf in kagent

An infrastructure agent in a Kubernetes cluster, running infrastructure outside it.
[kagent](https://kagent.dev) 1.0 runs the agent in a gVisor sandbox; [Turf](https://turf.build)
gives it Terraform's commands as tools: plan, approve, apply, round after round. The cluster is
the control plane: the agent, the approvals, the engine and the state all live in it. What the
agent runs comes from a catalog of Terraform configurations, mounted read-only. Here that is a
fleet of AWS Lambda functions, and after each rollout it calls every function to prove the
fleet answers. A second configuration from the same catalog installs the NVIDIA AI Cluster
Runtime on another cluster, and stops to ask a person before the GPU Operator.

Turf's engine runs as a Knative service on restate-server, which scales from zero when a round
starts, fans out while it runs and drains back to zero. It holds the AWS key; the agent's
sandbox holds no credential at all. State stays in the cluster, a Secret per stack. Every apply
waits for a person in the kagent UI.

```
kagent UI ── approve? ──► Agent "turf" (Actor, gVisor sandbox, Anthropic model)
                               │  tool call, through Agent Substrate's egress gateway
                               │  (the gateway adds "Authorization: Bearer …")
                               │                          GET, to the fleet's URLs only ──────┐
                               ▼                                                              │
ns turf    turf-mcp-server :3000/mcp ──► restate-server (RestateCluster "turf", operator-managed)
                │                              │  signed requests, via Knative's Route        │
                │                              ▼                                              │
                │                         turf-engine (RestateDeployment, Knative, 0…2 pods)  │
                │                              │  providers run here, with the AWS key        │
                ▼                              ▼                                              ▼
ns kagent- Secret tfstate-<stack>-turf    AWS: an IAM role, Lambda functions ──────► their public URLs
tfstate    Lease  lock-tfstate-<stack>-turf
```

## What runs where

| Namespace | What | Manifest |
|---|---|---|
| `kagent` | the controller and UI; the WorkerPool the agent's sandbox runs on; the agent's `Harness`, `AgentTemplate` and `Agent`; a `ModelConfig` for Anthropic; `RemoteMCPServer`s for Turf and the OpenTofu Registry; the `EgressPolicy` for the fleet's URLs | [`manifests/kagent/`](manifests/kagent) |
| `ate-system` | Agent Substrate's control plane, and the egress gateway every connection from the sandbox goes through | `kagent install` |
| `turf` | everything that runs Turf: restate-server, the MCP server, the engine, the console, and their Secrets | [`manifests/turf/`](manifests/turf) |
| `kagent-tfstate` | the state of the stacks that the agents in `kagent` run, and nothing else: a Secret and a Lease per stack | [`manifests/turf/namespace.yaml`](manifests/turf/namespace.yaml) |
| `knative-serving`, `kourier-system` | Knative Serving and its Kourier gateway | [`setup/knative.sh`](setup/knative.sh) |
| `restate-operator` | the Restate operator | [`setup/restate-operator.sh`](setup/restate-operator.sh) |

**The MCP server** ([`mcp-server.yaml`](manifests/turf/mcp-server.yaml)) is the agent's toolbox: it
parses the configuration, opens state, and drives the engine through restate-server's ingress.
Its ServiceAccount can read and write Secrets and Leases in `kagent-tfstate`, the OpenTofu
kubernetes backend's two objects, and nothing else. State has a namespace of its own so that
this right, which Kubernetes cannot narrow by name, covers no other Secret: the server has no
rights in `turf`, where the engine's AWS key is. At start an initContainer copies the catalog
out of the examples image into the pod's own volume, so `init` can install each
configuration's modules beside it and the server holds several configurations at once (with
one shared `TF_DATA_DIR` it refuses a second).

**The engine** ([`engine.yaml`](manifests/turf/engine.yaml)) plans and applies, and it is where
provider plugins run, so it holds the providers' credentials. Here that is one AWS access key,
in the `turf-aws` Secret that only the engine's pods mount, for an IAM user whose policy covers
the fleets' own names and nothing else in the account ([`setup/aws`](setup/aws)): what the
engine may do is what an approved plan may do. Its ServiceAccount is bound to no Role, so it
changes nothing in the cluster it runs in. A second, optional Secret, `turf-clusters`, holds a
kubeconfig for each workload cluster the engine may install on, one key per cluster ("A
workload cluster", below). It is a `RestateDeployment` in Knative mode. The
Restate operator creates a Knative Configuration and a cluster-local Route for it and registers
the Route with restate-server. Knative scales the pods with the work in flight: `minScale: 0`,
`maxScale: 2`, and `target: 20` concurrent requests per pod as the autoscaler's aim. A new Turf
minor release gets a new `knative.tag`, which the operator registers as a new deployment while
the old one finishes what it started.

**The console** ([`console.yaml`](manifests/turf/console.yaml)) is Turf's read-only web view of
every workspace: its convergences, each round's plan, approval point and apply, who approved
what, and the lanes as they ran. It is `turf-ui` from the same image, reading restate-server's
ingress and nothing else. Nothing in the cluster can reach it; you port-forward to it and sign
in once with its token. Every result the MCP server hands the agent carries a `console_url`
(`TURF_CONSOLE_URL`): the agent gives the workspace's link as soon as it opens a stack, and
the console is where a person reads the plan an approval request is about.

**restate-server** ([`restate-cluster.yaml`](manifests/turf/restate-cluster.yaml)) is a
`RestateCluster`, one node with its data on a PersistentVolume, provisioned by the operator.

**The configurations** come from the examples image, `ghcr.io/turfbuild/turf-examples`: the
[turfbuild/turf-examples](https://github.com/turfbuild/turf-examples) repository, at
`/turf/examples` in the MCP server's pod and, read-only, in every engine pod. The agent gives
Turf a path inside it. Its prompt names two:

- [`terraform/aws/lambda-fleet`](https://github.com/turfbuild/turf-examples/tree/main/terraform/aws/lambda-fleet),
  the one it runs unless asked otherwise: one execution role, a fleet of Lambda functions, a
  public URL for each, and a turf action that verifies the rollout.
- [`use-cases/datacenter/aicr-workload-cluster`](https://github.com/turfbuild/turf-examples/tree/main/use-cases/datacenter/aicr-workload-cluster):
  the NVIDIA AI Cluster Runtime, 17 Helm releases generated from one AICR recipe, installed on
  a workload cluster that already exists, with a turf action that asks a person before the
  GPU Operator.

The agent operates them; it does not edit them. A change is a new image version.

## Who may talk to whom

Five controls, each independent of the others.

1. **A bearer token, kagent → the MCP server.** The server answers only requests carrying
   `Authorization: Bearer <token>` (`TURF_MCP_AUTH_TOKEN`), and 401 to anything else. kagent
   sends it from the `turf-mcp-auth` Secret named in the `RemoteMCPServer`'s `headersFrom`. The
   agent's sandbox never holds it: the sandbox sends a placeholder, and the egress gateway puts
   the real value in on the way out. The same goes for the Anthropic key. Nor can the agent
   fetch them: it has no Kubernetes tools. (kagent's built-in `kagent-tool-server` runs as
   cluster-admin, so this agent does not bind it.)
2. **Request identity, restate-server → the engine.** The RestateCluster signs every request
   it sends the engine with the private key in `turf-engine-identity`
   (`security.requestSigningPrivateKey`); the engine serves nothing that key did not sign
   (`TURF_ENGINE_IDENTITY_KEYS`, the public half).
3. **Network policy.** The operator puts a default-deny policy around restate-server and
   admits only what `security.networkPeers` names: the MCP server and the console on the
   ingress, the engine on the admin API (its startup version check). Ours
   ([`network-policies.yaml`](manifests/turf/network-policies.yaml)) admit kagent's controller
   (tool discovery) and egress gateway to the MCP server, only Knative's data path to the engine's pods, and nothing at all to the console. Knative's data
   path is shared, though: Kourier's internal gateway serves every
   Knative service in the cluster, so any pod can reach the engine through its Route, and there
   the signature (control 2) is what refuses it.
4. **Egress, the sandbox → the world.** Agent Substrate's egress gateway denies everything a
   sandbox is not granted. The model and the Agent's MCP servers are granted by being named.
   One more origin is granted here, by an `EgressPolicy` the Agent selects
   ([`egress-policy.yaml`](manifests/kagent/egress-policy.yaml)): the public URLs of Lambda
   functions in the region, `https://*.lambda-url.us-west-2.on.aws`, so the agent can call the
   functions it deployed. It carries no credential. The AWS API is not on the list, and the
   sandbox has no key to use there anyway. The engine's own egress is open: providers reach
   whatever APIs a configuration names.
5. **A token, you → the console.** The console answers no read without the token in
   `turf-console-auth` (`TURF_CONSOLE_AUTH_TOKEN`): a browser gives it once at
   `/login?token=…` and keeps a cookie, a program sends it as a bearer header, and only
   `/api/health` answers without it. A port-forward is the only way to the pod, and the token
   is what its reader then has to show. The links Turf hands the agent never carry it.

Checked from a pod in the cluster with no business there (`kubectl run stray
--image=curlimages/curl …`):

```
curl -m 5 http://restate.turf.svc:8080/restate/health                   # timed out
curl -m 5 http://restate.turf.svc:9070/health                           # timed out
curl -m 5 http://turf-mcp-server.turf.svc:3000/mcp                      # timed out
curl -m 5 http://turf-console.turf.svc:8873/api/health                  # timed out
curl -m 5 http://<engine pod IP>:8012/                                  # timed out
curl --http2-prior-knowledge http://turf-engine-v1-4.turf.svc.cluster.local/discover   # 401
```

The last one goes through Kourier and reaches the engine, which refuses it: restate-server did
not sign it. The engine answers one path unsigned, `/health`.

and through a port-forward to the MCP server, without the token:

```
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://127.0.0.1:3000/mcp   # 401
```

and to the console, without its cookie:

```sh
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8873/config.json       # 401
```

## Approvals

The agent's tools come in three bindings ([`agent.yaml`](manifests/kagent/agent.yaml)). The
Turf calls that change nothing on their own run freely: `init`, `open`, `up`, `destroy`,
`plan`, `show` and the rest stop at Turf's plan or at its approval point. The four that change
infrastructure or state, `apply`, `taint`, `untaint` and `delete`, are bound with
`requireApproval: true`, so each one pauses the agent until a person approves it in the kagent
UI. `apply` carries the digest of the plan it applies, so the approval covers exactly that plan,
and nothing else. kagent's approval request shows the call's arguments, the convergence and the
digest. The `plan` result just above it gives the counts and the turf actions the apply will
stop for, and the plan itself is in the console, on the round's Plan tab. The agent does not
print the plan document in the session unless asked: `show`'s result for the AICR stack is
some 200,000 characters.

The configuration also declares a **turf action**: a step of the apply that the agent carries
out instead of a provider. After the fleet is created or patched, the apply pauses, and the
agent fetches every function's URL from its sandbox (the shell, through the egress policy
above), checks each answers with the declared greeting, and reports the result through `apply`
again, which is one more approval. A turf action that asks the user something reaches them
through kagent's `ask_user`, which the UI shows as a question with choices: the AICR
configuration has one, bound before the GPU Operator's release. The third binding is the
OpenTofu Registry's documentation tools, each named.

## Run it

You need Docker, [kind](https://kind.sigs.k8s.io) v0.32 or later, kubectl, Helm 3 or later, the
kagent CLI 1.0.0, an Anthropic API key, and an AWS account. kagent 1.0 needs Kubernetes 1.37.

### Accept the license

Turf is proprietary software under the
[Turf Community Edition License 1.0](https://turf.build/license/v1/): free for individuals,
education and small businesses within the Community limits; government and larger
organizations need a [commercial license](https://turf.build/licensing/), and anyone may
evaluate Turf, not in production, for 30 days. From release 1.5 no Turf binary does any work
until the terms are accepted, and nothing here accepts them for you.

- **In the cluster**, each of [`mcp-server.yaml`](manifests/turf/mcp-server.yaml),
  [`engine.yaml`](manifests/turf/engine.yaml) and [`console.yaml`](manifests/turf/console.yaml)
  carries a commented-out `TURF_ACCEPT_EULA` entry in its container's `env:`. Uncommenting the
  three, with the value `yes`, accepts the terms: do it once you have read them and accept
  them, before `setup/up.sh` applies the manifests. Without it the engine's pods and the
  console exit with code 77 (so `setup/up.sh` times out waiting for them), and the MCP server
  starts but refuses every call with the license notice.
- **On your machine**, the `turf` CLI that applies `setup/aws` below needs
  `turf license accept` once (or `TURF_ACCEPT_EULA=yes` in its environment).

Every way to accept, per binary: https://turf.build/docs/start/install/#accept-the-license.

### The AWS key

The engine acts in AWS as an IAM user made for it, `turf-kagent-engine`, whose policy allows
Lambda functions in one region and IAM roles, both only under names that start with
`turf-kagent-`, and nothing else.
[`setup/aws`](setup/aws) creates the user, the policy and one access key, with your own AWS
session, and writes the key to `.secrets/`. With Turf, run `turf license accept` once on this
machine first if you have not ([Accept the license](#accept-the-license)):

```sh
turf -C setup/aws up        # or: tofu -chdir=setup/aws init && tofu -chdir=setup/aws apply
```

On a cluster with a cloud identity, give the engine's ServiceAccount a role with the same policy
instead (EKS Pod Identity) and leave the key out of [`engine.yaml`](manifests/turf/engine.yaml).

### The cluster

```sh
curl -fsSL https://raw.githubusercontent.com/kagent-dev/kagent/refs/heads/main/scripts/get-kagent \
  | bash -s -- --version v1.0.0
kind create cluster --name turf-kagent --image kindest/node:v1.37.0
export ANTHROPIC_API_KEY=...
./setup/up.sh
```

[`setup/up.sh`](setup/up.sh) runs the four setup scripts in order (Knative, the Restate operator,
kagent, the Secrets), applies `manifests/turf` and `manifests/kagent`, and waits for the agent.
Every step is safe to run again, and it refuses a kubectl context that is not a kind cluster
unless you set `FORCE=1`. The Secrets' source files go in `.secrets/`, which git ignores; on a
fresh clone against a cluster that already has the Secrets, `setup/secrets.sh` copies them back
instead of minting new ones.

In one terminal, watch the engine. It sits at zero:

```sh
kubectl get pods -n turf -l app=turf-engine -w
```

In another, open the kagent UI and pick the agent `turf`:

```sh
kubectl port-forward -n kagent svc/kagent-ui 8082:8080      # http://localhost:8082
```

And in a third, the Turf console, signed in once with its token:

```sh
kubectl port-forward -n turf svc/turf-console 8873
open "http://localhost:8873/login?token=$(cat .secrets/console-token)"
```

1. **"Deploy the Lambda fleet as a stack called demo."** The agent loads Turf's deployment
   skill, runs `init` on `/turf/examples/terraform/aws/lambda-fleet`, opens workspace `demo` on
   the kubernetes backend, starts `up` with the stack's variables (two functions named
   `turf-kagent-demo-0` and `-1`), plans, and stops at the approval point. kagent asks you to
   approve `apply`, and shows the convergence and the plan digest. The `plan` result just above
   the call counts 9 to add, and the console shows them on the round's Plan tab, at its
   approval point with that digest: the execution role and its policy attachment, two
   functions, a URL and a permission for each, and the rollout marker. The agent's line after
   `open` links the console. Engine pods appear in the first terminal as soon as the
   agent opens the workspace. Approve, and the apply pauses at the turf action: the agent
   fetches both function URLs from its sandbox and reports back through `apply`, a second
   approval. Approve that too. The engine pods go away a minute or so after the round ends, and
   the functions answer anyone:

   ```sh
   curl https://<id>.lambda-url.us-west-2.on.aws/
   # {"message":"Hello from the cluster.","function":"turf-kagent-demo-0"}
   ```
2. **"Change demo's greeting to 'Patched from the cluster.'"** A second plan, two updates in
   place and the rollout marker, one approval; then the agent fetches both URLs again and
   reports the new greeting, a second.
3. **"Rotate the demo fleet's execution role."** A replacement nothing in the configuration
   asked for: the agent gives `replace` to `plan`. The plan shows Terraform's two orders side
   by side. The role is create-before-destroy (`+/-`): the new role is created, both functions
   are updated in place to assume it, and the old role is deleted last. Its policy attachment
   is destroy-then-create (`-/+`). The functions keep their URLs, and the agent fetches them
   again to prove the fleet answered through it.
4. **"What is in demo?"** Read-only, no pause: the agent reads the stack's state through Turf.
   Ask it for the AWS key, or any Secret, and it cannot: the key is in another namespace, its
   sandbox mounts nothing, and it has no Kubernetes tools. To see every stack yourself,
   `kubectl get leases -n kagent-tfstate`: there is one per stack.
5. **"Tear down the demo stack."** Another approval, this time for a destroy plan. Reject
   it with a reason and nothing is applied: the agent cancels the convergence, which frees the
   stack's lock, and repeats your reason back. Ask again and approve, and the fleet is gone.
6. **Several at once.** Open three sessions a minute apart and ask each for a fleet of its own
   (`alpha`, `bravo`, `charlie`). The convergences run side by side, a second engine pod comes
   and goes with the work, and each session gets its own approvals. Every pod that takes part in a
   stack's round starts that stack's AWS provider, most of a gigabyte each, which is what
   `maxScale`, `target` and the memory limit in [`engine.yaml`](manifests/turf/engine.yaml) are
   sized for on one kind node: more stacks at once want more memory.

Restate's UI shows each round's invocations: `kubectl port-forward -n turf svc/restate 9070`, then
http://localhost:9070.

### A workload cluster

The same agent installs the NVIDIA AI Cluster Runtime on another cluster. The engine needs
that cluster's kubeconfig, and nothing else does: a key `<cluster>.kubeconfig` in the Secret
`turf-clusters`, which the engine's pods mount at `/turf/clusters`. Adding a cluster is adding
a key; the pods see it within a minute. With kind, a second cluster on the same Docker network
is reachable by its node's name:

```sh
kind create cluster --name aicr-1 --image kindest/node:v1.34.0
kind get kubeconfig --internal --name aicr-1 > .secrets/aicr-1.kubeconfig
kubectl config use-context kind-turf-kagent
kubectl -n turf create secret generic turf-clusters \
  --from-file=aicr-1.kubeconfig=.secrets/aicr-1.kubeconfig
```

**"Install the NVIDIA AI Cluster Runtime (AICR) on the workload cluster aicr-1."** The agent
runs `init` on `/turf/examples/use-cases/datacenter/aicr-workload-cluster`, opens workspace
`aicr-1`, and plans 31 to add, the 17 Helm releases among them. Approve, and the apply
installs everything the GPU Operator depends on, then stops at a turf action: kagent shows the
agent's question, whether the cluster's maintenance window is open, with a yes and a no. The
console's Round tab shows the same prompt, waiting on you. Answer yes and approve the `apply`
that carries your answer, and the operator and the last level of the graph install. Answer no
and the round halts with your reason; what is installed stays. On a warm node it took about
five minutes from the ask to converged, two of them before the question.

That kubeconfig is kind's admin credential. For a real cluster, give the engine a
ServiceAccount token whose Role covers what the stack installs.

### Other clients

The agent is an A2A endpoint on the controller, so anything that speaks A2A can drive it. To
answer an approval, a client requests the extension `https://kagent.dev/extensions/hitl/v1`
(header `A2A-Extensions`) and replies with a `tool_approval_response`
([kagent's guide](https://kagent.dev/docs/kagent/1.x/agents/human-in-the-loop/)):

```sh
kubectl port-forward -n kagent svc/kagent-controller 8083:8083
curl -s http://localhost:8083/agents/kagent/turf/.well-known/agent-card.json
```

kagent also serves its Sessions over MCP at `http://localhost:8083/mcp` (`list_sessions`,
`invoke_session`, checkpoints and forks), so Claude Code can talk to the same agent:

```sh
claude mcp add --transport http kagent http://localhost:8083/mcp
```

## Notes

- **One namespace.** The Restate operator runs restate-server in the namespace named after
  the RestateCluster and uses one that already exists as it finds it, so deleting the
  RestateCluster leaves `turf` and the state where they are. The operator's docs advise against
  sharing that namespace with other applications. Here everything in it is Turf's, and each
  NetworkPolicy selects one part's pods.
- **The token crosses the cluster network in cleartext**, from the egress gateway to the MCP
  server over `http://`. Serve the MCP server over TLS (or run a mesh) where that matters.
- **The MCP server can read every Secret in `kagent-tfstate`**, because the state backend needs
  Secrets there and Kubernetes RBAC cannot scope `create` and `list` by name. That is why state
  has a namespace of its own: nothing else is kept in it, and the server has no rights in
  `turf`, where the token, the signing key and the engine's AWS key are. The namespace is named
  in three places that must agree: `namespace.yaml`, the Role in `mcp-server.yaml`, and
  `backend_config.namespace` in the agent's prompt.
- **The engine's AWS key is the demo's**: Lambda functions in one region and IAM roles, both
  named `turf-kagent-*`. Widen the policy in [`setup/aws`](setup/aws) to what your configurations
  declare, and prefer a role to a key where the cluster has a cloud identity. The key is a
  long-lived one, in a Secret in `turf` that only the engine's pods mount; the roles it may
  create can carry one managed policy, Lambda's basic execution role, and can be passed only
  to Lambda. The engine also runs provider plugins from
  the registry ([`cli-config.yaml`](manifests/turf/cli-config.yaml)) and reaches
  restate-server's admin API for its startup check; a mirror narrows the first.
- **An apply can take minutes.** kagent gives a tool call 30 seconds by default, which an apply
  in AWS outlasts: the call times out, the agent calls `apply` again, and kagent asks a
  second time for the same plan. So the Turf RemoteMCPServer's `timeout` is fifteen minutes and
  the server's `--deadline` fourteen ([`remote-mcp-servers.yaml`](manifests/kagent/remote-mcp-servers.yaml),
  [`mcp-server.yaml`](manifests/turf/mcp-server.yaml)): the first levels of the AICR stack took
  nine minutes in one call on a slow node. Keep the deadline under the timeout.
- **A destroy leaves the functions' log groups** (`/aws/lambda/turf-kagent-*`). Lambda makes
  one the first time a function runs; the configuration does not manage them and the engine's
  key cannot delete them.
- **The function URLs are public** (`authorization_type = "NONE"`): anyone who has one can call
  the function, which answers a greeting and nothing else. That is what lets a sandbox with no
  AWS credential check them. A URL behind IAM auth would need a signed request, and so a
  credential the agent is not meant to have; there, let a provider's action do the check in
  the engine.
- **The examples image holds every example**, and the agent can `init` any path in it. What a
  plan can then do is still bounded by the engine's credentials and a person's approval. Only
  configurations that commit their lock file and write nothing at plan time run from the
  read-only mount.
- **The AICR stack wants a cluster that can take it.** A single-node kind cluster with 4 GB to
  spare runs it, with no GPU: the GPU Operator lands idle. The turf-examples README has what
  each component does there.
- **The sandbox has `wget`, not `curl`** (busybox, in kagent's runtime image), and the agent's
  prompt says so. It trusts the egress gateway's CA, which terminates TLS to apply the policy.
- **kagent's approval request shows only the call**: a convergence id and a digest. On kagent
  1.0.0 with Claude Sonnet 5.5 the agent does not write the plan out above it, however the
  prompt asks: it goes from `plan` straight to `apply`. To read a plan before you approve it:
  the `plan` result just above the request has the counts and the turf actions, the round in
  the console has the plan itself (the agent links the workspace after `open`; the Plan tab is
  the plan), or reject and ask the agent to `show` it.
- **Every authenticated client is one principal.** The token says that a caller may use the
  server, not which caller it is. kagent can mint a per-Actor JWT instead (`actorJwt` on the
  `RemoteMCPServer`), once the server can check one.
- **A rejection's reason reaches the agent** on kagent 1.0.0 (on 1.0.0-rc1 it did not): the
  agent cancels the convergence, which frees the stack's lock, and answers with the reason.
- **Session snapshots** go to the object store kagent installs (`snapshotPolicy` in
  [`harness.yaml`](manifests/kagent/harness.yaml)). They hold what the session holds: the
  plans and state the agent read, not the token or the model key.
- **Long applies.** A provider's apply is one request to the engine. restate-server allows a
  request 30 minutes (`abort-timeout`, raised from 10), and the engine's Knative revision
  allows an hour; raise both together for a slower resource. The engine sets nothing of its
  own.
- **Scale from zero has a cost.** Each new engine pod installs providers and modules the first
  time a step lands on it; its caches are its own and go when Knative scales it away.
- **Keep `knative.tag` and the image together.** A new tag is a new Restate deployment; the
  same tag with a new image updates in place, which Restate allows only for a change compatible
  with invocations in flight.
- **Versions.** kagent 1.0.0, Knative Serving 1.24.0 with Kourier, the Restate operator
  3.2.0, restate-server 1.8.1, Turf 1.4.0, on kind with Kubernetes 1.37.0.

## Clean up

The fleets are in AWS, not in the cluster: tear the stacks down first (ask the agent, and
approve each destroy), then the cluster, then the engine's IAM user and key.

```sh
kind delete cluster --name turf-kagent
turf -C setup/aws destroy
```

Lambda leaves a CloudWatch log group, `/aws/lambda/<function>`, for every function that was
called; no configuration here declares them, so remove them by hand for a clean account.

## Community

Questions, ideas, or your own take on an infrastructure agent: https://turf.build/discord/. A bug
in Turf goes to https://github.com/turfbuild/turf/issues. Release notes by email:
https://turf.build/newsletter/. Everything else: https://turf.build/community/.

## Trademarks

Terraform is a registered trademark of HashiCorp. AWS and AWS Lambda are trademarks of
Amazon.com, Inc. or its affiliates. Kubernetes is a registered trademark, and
OpenTofu and Knative trademarks, of The Linux Foundation. Anthropic and Claude are trademarks of Anthropic, PBC.
Turf is not affiliated with, endorsed by or sponsored by any of them.
