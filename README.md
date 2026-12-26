# AWS Client VPN vs Cloudflare WARP: One Private VPC, Two Ways In

The same laptop and the same Microsoft Entra ID user reach the same three
private servers two ways, with the same rule enforced in both:
**engineers get the whole VPC, contractors only the web app.**

| | AWS Client VPN | Cloudflare WARP |
|---|---|---|
| Client | AWS VPN Client (OpenVPN) | Cloudflare One (WARP) client |
| Sign-in | Entra ID over **SAML**, at every connect | Entra ID, **once**, to enroll the device |
| Where traffic enters AWS | the endpoint's network card in the VPC | the cloudflared connector in the VPC |
| Split tunnel | the endpoint pushes the VPC route | the device profile includes the VPC CIDR |
| `app.lab.internal` | the endpoint pushes the VPC resolver as DNS | Local Domain Fallback: `lab.internal` -> VPC resolver, through the tunnel |
| Per-group access | **authorization rules** on the endpoint, by Entra group object ID (SAML `memberOf`) | **Gateway network policies**, by Entra group ID |
| Inbound from the internet | the endpoint's public VPN port | nothing: cloudflared dials out |
| Cost | $0.10/h per subnet association + $0.05/h per connected user | the connector instance; Zero Trust Free covers 50 users |

What each lab user gets, either way:

| | `linux.lab.internal` SSH | `windows.lab.internal` RDP | `app.lab.internal` HTTP |
|---|---|---|---|
| `engineer@<tenant>` (group `engineers`) | yes | yes | yes |
| `contractor@<tenant>` (group `contractors`) | **blocked** | **blocked** | yes |

## What it builds

```
                 laptop (one of the two at a time)
     AWS VPN Client                          Cloudflare WARP
        | OpenVPN UDP 443                       | WARP to Cloudflare
        | SAML sign-in at Entra                 | Gateway network policies
        v                                       v   (by Entra group)
  +-----------------+                     +------------------+
  | Client VPN      |                     | Cloudflare       |
  | endpoint        |                     | tunnel "cvw"     |
  | auth rules by   |                     | route            |
  | Entra group     |                     | 10.60.0.0/16     |
  +--------|--------+                     +--------^---------+
           |                                       | cloudflared dials out
  +--------|------- VPC 10.60.0.0/16, no public IPs ---|-----------------+
  |        v                                           |                 |
  |  servers 10.60.1.0/24:  endpoint ENI    connector 10.60.1.10         |
  |                         linux 10.60.1.20 (SSH)                       |
  |                         windows 10.60.1.30 (RDP)                     |
  |  app 10.60.2.0/24:      app 10.60.2.10 (NGINX)                       |
  |  Route 53 private zone lab.internal, VPC resolver 10.60.0.2          |
  |  NAT gateway: the way out only                                       |
  +----------------------------------------------------------------------+
```

Everything is one Terraform root, `01-lab`:

- `network.tf`: the VPC, three subnets, NAT, security groups (each server
  takes its one port from inside the VPC only) and the `lab.internal`
  private hosted zone.
- `servers.tf`: Ubuntu (SSH with a password for `labadmin`), Windows
  Server 2025 (RDP for `labadmin`) and the NGINX web app, whose page
  says which way the request came in. The passwords are in Secrets
  Manager.
- `entra.tf`: the lab users and groups, the **Client VPN SAML app**
  (entity ID `urn:amazon:webservices:clientvpn`, reply URL
  `http://127.0.0.1:35001`, a claims mapping policy that puts the user's
  group IDs in `memberOf`, and a token issuance policy that signs the
  whole SAML response), and the app Cloudflare's Entra login uses.

  Entra signs only the assertion by default. Client VPN wants the
  response signed too: without it the AWS VPN Client signs in at Entra,
  shows "Authentication successful", and then fails with "The provided
  credentials are incorrect".
- `clientvpn.tf`: the server certificate, the IAM SAML provider made from
  the Entra app's metadata, the endpoint (split tunnel, DNS 10.60.0.2,
  connection log `/cvw/clientvpn` in CloudWatch) and five authorization
  rules by group. The endpoint applies only the most specific rule that
  matches a destination, so the contractors' rules for the app subnet and
  the resolver would hide the engineers' VPC-wide rule there: engineers get
  those two ranges as well.
- `tunnel.tf`: the tunnel, its private route to the VPC and the
  connector (cloudflared in Docker; its token in SSM Parameter Store).
- `warp.tf`: Cloudflare's built-in Entra ID login, the device enrollment
  app (Entra login only, the two lab groups only), the lab device profile
  and three Gateway network policies.

The scripts:

- `apply.sh`, `destroy.sh`, `check_env.sh`, `validate.sh`
- `warp_client.sh`: throwaway WARP client containers, enrolled as the lab
  users the way a person enrolls a laptop (headless Entra sign-in with
  `signin.py`, then the registration link handed to `warp-cli`)
- `warp_settings.sh`: the account-wide Gateway proxy switch, saved and
  restored
- `get_password.sh`: the lab logins, plus the current MFA code

## The DNS choice for WARP

`app.lab.internal` lives in a Route 53 private hosted zone, which only the
VPC resolver (10.60.0.2) answers. Client VPN just pushes that resolver to
the laptop. For WARP, the lab uses **Local Domain Fallback** on the lab's
own device profile: `lab.internal` -> 10.60.0.2, which is inside the
profile's include range, so the lookup travels through the tunnel.

Local Domain Fallback only works when WARP handles DNS, so the lab profile
uses mode **Traffic and DNS** (`warp`). The alternative was a DNS-only
public record pointing at a private IP. That would need no DNS mode, but
the name would be public, and it would no longer be the same name the
Client VPN user types. The impact stays lab-scoped:

- The profile matches **only** members of `engineers` and `contractors`.
  Your own enrollment and every other device keep the default profile.
- While a laptop is enrolled as a lab user and WARP is connected, its DNS
  queries go to Cloudflare's resolver (Gateway). Its *traffic* still only
  goes through WARP for 10.60.0.0/16.
- Disconnect WARP, or delete the registration, and the laptop is back to
  its own DNS.

## Prerequisites

- AWS credentials (us-east-1).
- An Entra ID tenant and a service principal in `ARM_CLIENT_ID`,
  `ARM_CLIENT_SECRET`, `ARM_TENANT_ID` that may create users, groups, app
  registrations, and claims mapping and token issuance policies.
- A Cloudflare account with **Zero Trust** set up (a team name; the Free
  plan is enough) and any active zone in it (`CF_ZONE` in `lab.env`; the
  lab adds no records to it).
- `CLOUDFLARE_API_TOKEN` exported, with:
  - Account > Cloudflare Tunnel > Edit
  - Account > Access: Apps and Policies > Edit
  - Account > Access: Organizations, Identity Providers, and Groups > Edit
  - Account > Zero Trust > Edit
  - read access to the zone
- `aws`, `terraform`, `jq`, `curl`, `az`, `python3`, and Docker usable by
  your user. `apply.sh` installs Playwright and headless Chromium in
  `.venv` (git-ignored) for the Entra sign-ins.

`./check_env.sh` checks all of this. On a fresh build it also refuses to
start if the tenant already has users `engineer@` / `contractor@`, groups
`engineers` / `contractors`, or an app with the Client VPN entity ID, or
if the Cloudflare account already has a device enrollment app.

## Account-wide settings

| Setting | What the lab does |
|---|---|
| Device enrollment app (Access app of type `warp`, one per account) | creates it with the lab's Entra login and policy; deletes it on destroy |
| Gateway proxy for TCP and UDP (device settings) | turns it on only if either is off, after saving the settings; restores them exactly on destroy (`warp_settings.sh`) |

The account's default device profile, its Local Domain Fallback list,
DNS policies and other apps are not touched. Gateway network policies
are added at precedence 9101 to 9103.

**MFA.** With Entra security defaults on, every new user must register
MFA at the first sign-in. The first `warp_client.sh up` registers an
authenticator app for each lab user (secret in `keys/`, git-ignored), so
on a laptop Entra only asks for a 6-digit code. `./get_password.sh`
prints the current one.

## Build

```bash
export CLOUDFLARE_API_TOKEN=...   # and the ARM_* variables
./apply.sh
```

The build takes about **12 minutes** (11m38s for a fresh `apply.sh`,
validate included). The Client VPN subnet association
takes 5 to 10 minutes on its own, and Windows takes about 5 minutes to
register with SSM.

It ends with `validate.sh`:

```
#  Check             Result                                               Status
-- ----------------  ---------------------------------------------------- ------
1  Nothing public    4 instances, 0 with a public IP                      PASS
2  lab.internal      app.lab.internal = 10.60.2.10, page loads in VPC     PASS
3  Endpoint          available, SAML, split, DNS 10.60.0.2, route 10.60.0 PASS
4  Auth rules        engineers VPC + app + DNS; contractors app + DNS     PASS
5  SAML provider     Entra tenant metadata with signing certificate       PASS
6  SAML engineer     response + assertion signed; memberOf c564d1d9...    PASS
7  SAML contractor   response + assertion signed; memberOf 9b15bafb...    PASS
8  Tunnel            healthy, private route 10.60.0.0/16                  PASS
9  Enrollment        Entra login only; engineers or contractors           PASS
10 Device profile    lab groups; include 10.60.0.0/16; lab.internal -> 10 PASS
11 Gateway           allow eng, allow con (app+DNS), block; proxy TCP/UDP PASS
12 WARP engineer     cvw-engineer: Connected, as engineer@                PASS
13 Eng: web          app.lab.internal = 10.60.2.10; page via Cloudflare W PASS
14 Eng: SSH          labadmin@linux.lab.internal -> ip-10-60-1-20         PASS
15 Eng: RDP          windows.lab.internal:3389 answers (0300)             PASS
16 WARP contractor   cvw-contractor: Connected, as contractor@            PASS
17 Con: web          page via Cloudflare WARP                             PASS
18 Con: SSH          linux.lab.internal:22 blocked                        PASS
19 Con: RDP          windows.lab.internal:3389 blocked                    PASS

NOTE: All 19 checks passed.
```

Client VPN is checked up to the SAML assertion: `signin.py` sends Entra
the same request the AWS VPN Client sends and reads the response it
posts back to `127.0.0.1:35001`: both the response and the assertion
signed, the right recipient, audience and `memberOf`. Connecting end to end needs the AWS
VPN Client itself (it hands the assertion to a patched OpenVPN), so that
part is done from a laptop.

## Try it from a laptop

Use one client at a time: both route 10.60.0.0/16.

A browser that is already signed in to Entra (or to the team's Access
domain) signs the next user in silently, without asking. To switch users,
sign out of both first, or use a private window.

**AWS Client VPN**
1. In the AWS VPN Client: File > Manage Profiles > Add Profile, and pick
   `aws-warp-vs-client-vpn.ovpn` (written by `apply.sh`; it holds only the
   endpoint address and the lab CA).
2. Connect. The browser opens at Entra: sign in as
   `engineer@<tenant>` with the password and code from
   `./get_password.sh engineer`.
3. Open `http://app.lab.internal`, `ssh labadmin@linux.lab.internal`,
   RDP to `windows.lab.internal` (passwords: `./get_password.sh linux`,
   `./get_password.sh windows`).
4. Disconnect, connect again as `contractor@<tenant>`: the page loads,
   SSH and RDP time out.

**Cloudflare WARP**
1. In the WARP client: Preferences > Account > Login to Cloudflare Zero
   Trust, enter the team name (`terraform -chdir=01-lab output team_name`).
2. Sign in with Entra as `engineer@<tenant>`. The device gets the lab
   profile: only 10.60.0.0/16 goes through WARP.
3. Same tests as above. The web page now says it came in through the
   cloudflared connector.
4. To switch to the contractor, log out of Zero Trust in the client
   (or delete the registration) and enroll again as `contractor@`.

## Cost

About **$0.25/hour** while up, plus **$0.05/hour per connected Client VPN
user**:

| Item | $/hour |
|---|---|
| Client VPN subnet association | 0.10 |
| NAT gateway + its public IPv4 | 0.05 |
| Windows Server t3.medium | 0.06 |
| 3 x t3.micro (Linux, app, connector) | 0.03 |
| EBS, Secrets Manager, Route 53 zone | ~0.01 |

Cloudflare Zero Trust Free covers up to 50 users.

## Teardown

```bash
./destroy.sh
```

It removes the WARP client containers and **every WARP device a lab user
registered, a laptop included**, then everything Terraform made in AWS,
Entra ID and Cloudflare, then restores the account's device settings if
`apply.sh` changed them. Last, it searches AWS (by tag and name), Entra
ID, Cloudflare and Docker for anything left and fails if it finds any.
