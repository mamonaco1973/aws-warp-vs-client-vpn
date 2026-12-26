#!/usr/bin/env python3
"""Generate the README architecture diagram, one SVG per colour scheme.

Two files rather than one self-switching file: GitHub strips <style> blocks
from inline SVG, so a `prefers-color-scheme` media query inside the document
is silently dropped. The README pairs them with <picture>, which GitHub does
honour.

  architecture-{light,dark}.svg — one laptop, two ways into the same
                                  private VPC: AWS Client VPN (SAML
                                  sign-in at Entra, authorization rules
                                  by group) and Cloudflare WARP (Entra
                                  enrollment, Gateway policies by group,
                                  the tunnel the cloudflared connector
                                  dialed out).

Run:  python make_diagram.py
"""

import os

HERE = os.path.dirname(os.path.abspath(__file__))

FONT = "-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif"

THEMES = {
    "dark": {
        "bg": "#0d1117", "panel": "#161b22", "text": "#e6edf3",
        "muted": "#8b949e", "rule": "#30363d",
        "purple": "#c39be8", "green": "#3fb950", "blue": "#58a6ff",
        "amber": "#f2c163", "navy": "#c8d6e8", "pink": "#f778ba",
    },
    "light": {
        "bg": "#ffffff", "panel": "#f6f8fa", "text": "#1f2328",
        "muted": "#59636e", "rule": "#d1d9e0",
        "purple": "#8250df", "green": "#1a7f37", "blue": "#0969da",
        "amber": "#9a6700", "navy": "#475467", "pink": "#bf3989",
    },
}

# Lucide icon paths, on a 24-unit grid.
ICONS = {
    "laptop": ['<path d="M18 5a2 2 0 0 1 2 2v8.526a2 2 0 0 0 .212.897l1.068 '
               '2.127a1 1 0 0 1-.9 1.45H3.62a1 1 0 0 1-.9-1.45l1.068-2.127A2 '
               '2 0 0 0 4 15.526V7a2 2 0 0 1 2-2z"/>',
               '<path d="M20.054 15.987H3.946"/>'],
    "badge": ['<path d="M3.85 8.62a4 4 0 0 1 4.78-4.77 4 4 0 0 1 6.74 0 4 4 0 '
              '0 1 4.78 4.78 4 4 0 0 1 0 6.74 4 4 0 0 1-4.77 4.78 4 4 0 0 '
              '1-6.75 0 4 4 0 0 1-4.78-4.77 4 4 0 0 1 0-6.76Z"/>',
              '<path d="m9 12 2 2 4-4"/>'],
    "shield": ['<path d="M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 '
               '20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 '
               '1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z"/>'],
    "cloud": ['<path d="M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 '
              '9Z"/>'],
    "signpost": ['<path d="M12 13v8"/>', '<path d="M12 3v3"/>',
                 '<path d="M18 6a2 2 0 0 1 1.387.56l2.307 2.22a1 1 0 0 1 0 '
                 '1.44l-2.307 2.22A2 2 0 0 1 18 13H6a2 2 0 0 1-1.387-.56l-2.306'
                 '-2.22a1 1 0 0 1 0-1.44l2.306-2.22A2 2 0 0 1 6 6z"/>'],
    "server": ['<rect width="20" height="8" x="2" y="2" rx="2" ry="2"/>',
               '<rect width="20" height="8" x="2" y="14" rx="2" ry="2"/>',
               '<line x1="6" x2="6.01" y1="6" y2="6"/>',
               '<line x1="6" x2="6.01" y1="18" y2="18"/>'],
    "terminal": ['<path d="m7 11 2-2-2-2"/>', '<path d="M11 13h4"/>',
                 '<rect width="18" height="18" x="3" y="3" rx="2" ry="2"/>'],
    "monitor": ['<rect width="20" height="14" x="2" y="3" rx="2"/>',
                '<line x1="8" x2="16" y1="21" y2="21"/>',
                '<line x1="12" x2="12" y1="17" y2="21"/>'],
    "globe": ['<circle cx="12" cy="12" r="10"/>',
              '<path d="M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20"/>',
              '<path d="M2 12h20"/>'],
    "book": ['<path d="M4 19.5v-15A2.5 2.5 0 0 1 6.5 2H19a1 1 0 0 1 1 1v18a1 '
             '1 0 0 1-1 1H6.5a1 1 0 0 1 0-5H20"/>'],
    "network": ['<rect x="16" y="16" width="6" height="6" rx="1"/>',
                '<rect x="2" y="16" width="6" height="6" rx="1"/>',
                '<rect x="9" y="2" width="6" height="6" rx="1"/>',
                '<path d="M5 16v-3a1 1 0 0 1 1-1h12a1 1 0 0 1 1 1v3"/>',
                '<path d="M12 12V8"/>'],
}


def _esc(s):
    """Escape the three characters that matter in SVG text."""
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


# ==============================================================================
# Layout
# ==============================================================================
#
# The laptop top middle with Entra ID under it. AWS Client VPN on the
# left (amber), Cloudflare WARP on the right (green): both land in the
# same VPC, where a navy bus fans out to the four destinations. Dashed
# edges are the Entra sign-ins (blue) and the connector's way out. The
# tunnel arrow points down, the way requests travel, though the
# connector opened it from below.
# ==============================================================================

AW, AH = 1640, 1000
NH = 96                                    # node height
TITLE_PX, SUB_PX, EDGE_PX = 24, 16, 16

# AWS is an L: the Client VPN endpoint top left, the VPC across the
# bottom. Cloudflare sits in its own box top right, outside AWS.
AWS_OUTLINE = "M30,200 H466 V540 H1610 V980 H30 Z"
CF_BOX = (1080, 200, 530, 320)             # x, y, w, h
VPC_BOX = (60, 560, 1520, 370)             # x, y, w, h

# id: (x, y, width, colour key, icon, title, subtitle)
NODES = {
    "laptop":    (620, 40, 360, "purple", "laptop", "Laptop",
                  "AWS VPN Client or WARP"),
    "entra":     (620, 230, 360, "blue", "badge", "Microsoft Entra ID",
                  "engineers · contractors"),
    "cvpn":      (50, 230, 400, "amber", "shield", "Client VPN endpoint",
                  "SAML · split tunnel · 5 rules"),
    "gateway":   (1110, 230, 470, "green", "cloud", "WARP + Gateway",
                  "lab device profile · network policies"),
    "tunnel":    (1110, 390, 470, "green", "signpost", "Tunnel \u201ccvw\u201d",
                  "private route 10.60.0.0/16"),
    "eni":       (95, 590, 330, "amber", "network", "Endpoint ENI",
                  "servers subnet · source NAT"),
    "nat":       (640, 590, 360, "navy", "network", "NAT gateway",
                  "the VPC's only way out"),
    "connector": (1190, 590, 370, "green", "network", "cloudflared",
                  "10.60.1.10 · Docker"),
    "linux":     (95, 760, 330, "navy", "terminal", "linux · SSH",
                  "10.60.1.20"),
    "windows":   (450, 760, 330, "navy", "monitor", "windows · RDP",
                  "10.60.1.30"),
    "app":       (810, 760, 350, "navy", "globe", "app · NGINX",
                  "10.60.2.10 · app subnet"),
    "resolver":  (1190, 760, 370, "pink", "book", "Route 53 resolver",
                  "10.60.0.2 · lab.internal"),
}


def _r(nid):
    """Return the bounding box and centre of a node.

    Args:
        nid: Key into NODES.

    Returns:
        (left, top, right, bottom, centre-x, centre-y).
    """
    x, y, w = NODES[nid][0], NODES[nid][1], NODES[nid][2]
    return x, y, x + w, y + NH, x + w / 2, y + NH / 2


BUS_Y = 725

# id: (path, colour key, label, label_x, label_y, anchor, dashed, arrow)
EDGES = {
    "e_cvpn":    (f"M{_r('laptop')[0]},110 H430 V{_r('cvpn')[1] - 5}",
                  "amber", "OpenVPN · UDP 443", 442, 180, "start", False,
                  True),
    "e_warp":    (f"M{_r('laptop')[2]},110 H1250 V{_r('gateway')[1] - 5}",
                  "green", "WARP", 1262, 180, "start", False, True),
    "e_signin":  (f"M800,{_r('laptop')[3]} V{_r('entra')[1] - 5}", "blue",
                  "sign in (browser, MFA)", 812, 190, "start", True, True),
    "e_saml":    (f"M{_r('entra')[0]},278 H{_r('cvpn')[2] + 5}", "blue",
                  "SAML · memberOf", 476, 268, "start", True, True),
    "e_oidc":    (f"M{_r('entra')[2]},278 H{_r('gateway')[0] - 5}", "blue",
                  "OIDC · groups", 1042, 268, "middle", True, True),
    "e_route":   (f"M1345,{_r('gateway')[3]} V{_r('tunnel')[1] - 5}",
                  "green", "", 0, 0, "start", False, True),
    "e_tunnel":  (f"M1375,{_r('tunnel')[3]} V{_r('connector')[1] - 5}",
                  "green", "tunnel (dialed out)", 1387, 530, "start",
                  False, True),
    "e_into":    (f"M260,{_r('cvpn')[3]} V{_r('eni')[1] - 5}", "amber",
                  "client traffic", 272, 450, "start", False, True),
    "e_out":     (f"M{_r('connector')[0]},638 H{_r('nat')[2] + 5}", "navy",
                  "outbound", 1095, 628, "middle", True, True),
    "e_eni_bus": (f"M260,{_r('eni')[3]} V{BUS_Y}", "amber", "", 0, 0,
                  "start", False, False),
    "e_con_bus": (f"M1375,{_r('connector')[3]} V{BUS_Y}", "green", "", 0, 0,
                  "start", False, False),
    "e_bus":     (f"M260,{BUS_Y} H1375", "navy",
                  "source = the ENI or the connector", 820, 718, "middle",
                  False, False),
    "e_linux":   (f"M260,{BUS_Y} V{_r('linux')[1] - 5}", "navy", "", 0, 0,
                  "start", False, True),
    "e_windows": (f"M615,{BUS_Y} V{_r('windows')[1] - 5}", "navy", "", 0, 0,
                  "start", False, True),
    "e_app":     (f"M985,{BUS_Y} V{_r('app')[1] - 5}", "navy", "", 0, 0,
                  "start", False, True),
    "e_dns":     (f"M1375,{BUS_Y} V{_r('resolver')[1] - 5}", "navy", "", 0,
                  0, "start", False, True),
}


def node_svg(nid, t):
    """Render one service box: rounded panel, icon, title, subtitle.

    Args:
        nid: Key into NODES.
        t: Theme colour map.

    Returns:
        The SVG fragment as a string.
    """
    x, y, w, key, icon, title, sub = NODES[nid]
    colour = t[key]
    scale = 1.25
    isz = 24 * scale
    ix, iy = x + 20, y + (NH - isz) / 2
    tx = x + 20 + isz + 14
    return "".join([
        f'<rect x="{x}" y="{y}" width="{w}" height="{NH}" rx="10" ry="10" '
        f'fill="{t["panel"]}" stroke="{colour}" stroke-width="2"/>',
        f'<g transform="translate({ix},{iy}) scale({scale})" fill="none" '
        f'stroke="{colour}" stroke-width="2" stroke-linecap="round" '
        f'stroke-linejoin="round">' + "".join(ICONS[icon]) + "</g>",
        f'<text x="{tx}" y="{y + NH/2 - 4}" font-family="{FONT}" '
        f'font-size="{TITLE_PX}" font-weight="600" fill="{t["text"]}">'
        f'{_esc(title)}</text>',
        f'<text x="{tx}" y="{y + NH/2 + 22}" font-family="{FONT}" '
        f'font-size="{SUB_PX}" fill="{t["muted"]}">{_esc(sub)}</text>',
    ])


def edge_svg(eid, t):
    """Render one line, with an arrowhead if it has one, plus its label.

    Args:
        eid: Key into EDGES.
        t: Theme colour map.

    Returns:
        The SVG fragment as a string.
    """
    d, key, label, lx, ly, anchor, dashed, arrow = EDGES[eid]
    colour = t[key]
    dash = ' stroke-dasharray="7 6"' if dashed else ""
    head = f' marker-end="url(#a_{eid})"' if arrow else ""
    out = (f'<path d="{d}" fill="none" stroke="{colour}" stroke-width="2"'
           f'{dash}{head}/>')
    if label:
        out += (f'<text x="{lx}" y="{ly}" text-anchor="{anchor}" '
                f'font-family="{FONT}" font-size="{EDGE_PX}" font-weight="600" '
                f'fill="{colour}">{_esc(label)}</text>')
    return out


def _boundaries(t):
    """Render the dashed AWS, VPC and Cloudflare boundaries with captions."""
    dash = (f'fill="none" stroke="{t["rule"]}" stroke-width="2" '
            f'stroke-dasharray="10 8"')
    cap = f'font-family="{FONT}" font-size="18" font-weight="600"'
    cx, cy, cw, ch = CF_BOX
    vx, vy, vw, vh = VPC_BOX
    return (f'<path d="{AWS_OUTLINE}" {dash}/>'
            f'<text x="50" y="968" {cap} fill="{t["muted"]}">'
            f'AWS · us-east-1</text>'
            f'<rect x="{vx}" y="{vy}" width="{vw}" height="{vh}" rx="14" '
            f'{dash}/>'
            f'<text x="{vx + 20}" y="{vy + vh - 14}" {cap} '
            f'fill="{t["muted"]}">VPC 10.60.0.0/16 · no public IPs</text>'
            f'<text x="{vx + vw - 20}" y="{vy + vh - 14}" text-anchor="end" '
            f'{cap} fill="{t["text"]}">engineers: all four · contractors: '
            f'app + DNS only</text>'
            f'<rect x="{cx}" y="{cy}" width="{cw}" height="{ch}" rx="14" '
            f'{dash}/>'
            f'<text x="{cx + 20}" y="{cy + ch - 12}" {cap} '
            f'fill="{t["muted"]}">Cloudflare Zero Trust</text>')


def _legend(t):
    """Render the key for edge colours and dashes, top left."""
    x, y = 40, 52
    rows = [("amber", False, "AWS Client VPN"),
            ("green", False, "Cloudflare WARP, through the tunnel"),
            ("navy", False, "inside the VPC"),
            ("blue", True, "Entra sign-in and group claims")]
    out = []
    for i, (key, dashed, text) in enumerate(rows):
        yy = y + i * 30
        dash = ' stroke-dasharray="7 6"' if dashed else ""
        out.append(f'<line x1="{x}" y1="{yy}" x2="{x + 50}" y2="{yy}" '
                   f'stroke="{t[key]}" stroke-width="3"{dash}/>')
        out.append(f'<text x="{x + 64}" y="{yy + 6}" font-family="{FONT}" '
                   f'font-size="{EDGE_PX}" fill="{t["text"]}">'
                   f'{_esc(text)}</text>')
    return "".join(out)


ALT = ("One laptop reaches the same private VPC two ways, one at a time. "
       "With the AWS VPN Client it connects over OpenVPN, UDP 443, to the "
       "Client VPN endpoint, after a SAML sign-in at Microsoft Entra ID "
       "whose memberOf claim carries the user's group; the endpoint's "
       "authorization rules by group decide which ranges the user may "
       "reach, and traffic enters the VPC from the endpoint's network card "
       "in the servers subnet. With Cloudflare WARP, the laptop enrolls "
       "through an Entra sign-in, Gateway network policies by Entra group "
       "decide what it may reach, and traffic follows the tunnel's private "
       "route down to the cloudflared connector, which dialed out through "
       "the NAT gateway. Inside the VPC both reach a Linux server over SSH, "
       "a Windows server over RDP, an NGINX web app and the Route 53 "
       "resolver for lab.internal. Engineers reach all four; contractors "
       "only the web app and DNS. Nothing in the VPC has a public IP.")


def build_architecture(t):
    """Build the whole diagram for one theme.

    Args:
        t: Theme colour map.

    Returns:
        A complete SVG document as a string.
    """
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{AW}" '
           f'height="{AH}" viewBox="0 0 {AW} {AH}" role="img" '
           f'aria-label="{_esc(ALT)}">', "<defs>"]
    # One marker per edge: a shared marker cannot carry per-edge colour.
    for eid, spec in EDGES.items():
        out.append(
            f'<marker id="a_{eid}" viewBox="0 0 10 10" refX="9" refY="5" '
            f'markerWidth="5" markerHeight="5" orient="auto-start-reverse">'
            f'<path d="M0,0 L10,5 L0,10 z" fill="{t[spec[1]]}"/></marker>')
    out.append("</defs>")
    out.append(f'<rect width="{AW}" height="{AH}" fill="{t["bg"]}"/>')

    out.append(_boundaries(t))
    out.append(_legend(t))

    for eid in EDGES:
        out.append(edge_svg(eid, t))
    for nid in NODES:
        out.append(node_svg(nid, t))
    out.append("</svg>")
    return "".join(out)


def main():
    """Write architecture-light.svg and architecture-dark.svg here."""
    for name, theme in THEMES.items():
        path = os.path.join(HERE, f"architecture-{name}.svg")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(build_architecture(theme))
        print(f"  architecture-{name}.svg")


if __name__ == "__main__":
    main()
