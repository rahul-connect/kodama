"""Kodama launch visuals: three original flat illustrations, drawn in code (no people's faces, no text).

    python3 docs/media/scenes/make_scenes.py            # writes the .svg files next to this script
Then render each to a 1600x900 PNG (16:9), e.g. with headless Chrome:
    "<Chrome>" --headless=new --hide-scrollbars --window-size=1600,900 --screenshot=<name>.png file://<name>.svg

Palette: ink #141A28, paper #F3ECE2, vermilion #E5482D, plus muted blues and greys.
"""
from pathlib import Path

INK, PAPER, VERM = "#141A28", "#F3ECE2", "#E5482D"
W, H = 1600, 900
HERE = Path(__file__).parent


def svg(body: str, defs: str = "") -> str:
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}">'
            f"<defs>{defs}</defs>{body}</svg>\n")


def waves(y0: float, n: int, color: str, opacity: float, step: int = 44, seed: int = 0) -> str:
    """Short horizontal strokes on the water."""
    out = []
    for i in range(n):
        y = y0 + i * step
        off = ((i * 137 + seed) % 260)
        for x in range(-200 + off, W, 260):
            w = 70 + (x * 7 + i * 13) % 60
            out.append(f'<rect x="{x}" y="{y:.0f}" width="{w}" height="4" rx="2" fill="{color}" opacity="{opacity}"/>')
    return "".join(out)


def lantern_keeper() -> str:
    """A lighthouse at dusk on a rocky point, its beam sweeping over the sea."""
    defs = f"""
      <linearGradient id="sky" x1="0" y1="0" x2="0" y2="1">
        <stop offset="0" stop-color="#2B3A5C"/><stop offset="0.55" stop-color="#8C6F7E"/>
        <stop offset="0.85" stop-color="#E9A27E"/><stop offset="1" stop-color="#F3C9A0"/>
      </linearGradient>
      <linearGradient id="sea" x1="0" y1="0" x2="0" y2="1">
        <stop offset="0" stop-color="#3D4F72"/><stop offset="1" stop-color="{INK}"/>
      </linearGradient>
      <linearGradient id="beam" x1="0" y1="0" x2="1" y2="0">
        <stop offset="0" stop-color="#FFE9C4" stop-opacity="0.75"/><stop offset="1" stop-color="#FFE9C4" stop-opacity="0"/>
      </linearGradient>"""
    body = f"""
      <rect width="{W}" height="{H}" fill="url(#sky)"/>
      <circle cx="420" cy="560" r="70" fill="{VERM}" opacity="0.85"/>
      <g fill="{PAPER}" opacity="0.5"><circle cx="1180" cy="120" r="2.5"/><circle cx="1320" cy="80" r="2"/>
        <circle cx="980" cy="70" r="2"/><circle cx="1460" cy="160" r="2.5"/><circle cx="760" cy="110" r="1.8"/></g>
      <rect y="560" width="{W}" height="{H-560}" fill="url(#sea)"/>
      <rect x="300" y="575" width="240" height="5" rx="2.5" fill="{VERM}" opacity="0.55"/>
      <rect x="330" y="600" width="180" height="4" rx="2" fill="{VERM}" opacity="0.4"/>
      <rect x="360" y="622" width="120" height="4" rx="2" fill="{VERM}" opacity="0.3"/>
      {waves(650, 6, PAPER, 0.12, seed=3)}
      <polygon points="1135,268 120,120 120,470" fill="url(#beam)"/>
      <polygon points="1135,268 1600,190 1600,330" fill="url(#beam)" opacity="0.6"/>
      <path d="M940 900 L960 640 Q1040 590 1130 600 Q1250 585 1330 640 Q1420 660 1600 650 L1600 900 Z" fill="#1E2537"/>
      <path d="M1010 640 Q1080 610 1150 618 Q1230 610 1290 640 Z" fill="#2F3850"/>
      <polygon points="1100,612 1170,612 1158,330 1112,330" fill="{PAPER}"/>
      <polygon points="1104,560 1166,560 1163,505 1107,505" fill="{VERM}"/>
      <polygon points="1110,440 1160,440 1158,395 1112,395" fill="{VERM}"/>
      <rect x="1098" y="318" width="74" height="14" rx="3" fill="{INK}"/>
      <rect x="1110" y="268" width="50" height="50" rx="4" fill="#FFE9C4"/>
      <rect x="1110" y="268" width="50" height="50" rx="4" fill="none" stroke="{INK}" stroke-width="5"/>
      <line x1="1135" y1="268" x2="1135" y2="318" stroke="{INK}" stroke-width="4"/>
      <path d="M1100 268 Q1135 225 1170 268 Z" fill="{INK}"/>
      <rect x="1131" y="226" width="8" height="18" rx="2" fill="{INK}"/>
      <rect x="1128" y="560" width="14" height="52" rx="3" fill="{INK}" opacity="0.8"/>"""
    return svg(body, defs)


def harbor_lights() -> str:
    """A small harbour at night: a quay with lamps, moored boats and their reflections."""
    defs = """
      <linearGradient id="nsky" x1="0" y1="0" x2="0" y2="1">
        <stop offset="0" stop-color="#0E1320"/><stop offset="1" stop-color="#26324D"/>
      </linearGradient>
      <radialGradient id="glow"><stop offset="0" stop-color="#FFD9A0" stop-opacity="0.55"/>
        <stop offset="1" stop-color="#FFD9A0" stop-opacity="0"/></radialGradient>"""
    lamps, refl = [], []
    for x in (180, 520, 860, 1200, 1500):
        lamps.append(f'<circle cx="{x}" cy="380" r="70" fill="url(#glow)"/>'
                     f'<rect x="{x-4}" y="390" width="8" height="140" fill="#0B0F18"/>'
                     f'<rect x="{x-16}" y="368" width="32" height="26" rx="6" fill="#FFD9A0"/>'
                     f'<rect x="{x-20}" y="362" width="40" height="8" rx="3" fill="#0B0F18"/>')
        for i, w in enumerate((40, 30, 22, 14)):
            refl.append(f'<rect x="{x - w/2:.0f}" y="{610 + i*34}" width="{w}" height="5" rx="2.5" '
                        f'fill="#FFD9A0" opacity="{0.5 - i*0.1:.2f}"/>')

    def boat(x, y, s, hull, cabin, light=True):
        return (f'<g transform="translate({x} {y}) scale({s})">'
                f'<path d="M-120 0 L120 0 L95 42 L-95 42 Z" fill="{hull}"/>'
                f'<rect x="-40" y="-46" width="80" height="46" rx="6" fill="{cabin}"/>'
                f'<rect x="-26" y="-34" width="22" height="18" rx="3" fill="{"#FFD9A0" if light else "#3D4F72"}"/>'
                f'<rect x="6" y="-34" width="22" height="18" rx="3" fill="#3D4F72"/>'
                f'<rect x="-3" y="-150" width="6" height="104" fill="#0B0F18"/>'
                f'<line x1="0" y1="-148" x2="110" y2="-2" stroke="#0B0F18" stroke-width="3"/>'
                f'<rect x="-120" y="38" width="240" height="6" rx="3" fill="{VERM}" opacity="0.8"/></g>')

    body = f"""
      <rect width="{W}" height="{H}" fill="url(#nsky)"/>
      <circle cx="1310" cy="140" r="44" fill="{PAPER}" opacity="0.9"/>
      <circle cx="1292" cy="128" r="44" fill="#0E1320" opacity="0.0"/>
      <g fill="{PAPER}" opacity="0.55"><circle cx="200" cy="90" r="2"/><circle cx="420" cy="160" r="1.6"/>
        <circle cx="700" cy="70" r="2.2"/><circle cx="980" cy="130" r="1.6"/><circle cx="1500" cy="60" r="2"/>
        <circle cx="560" cy="240" r="1.4"/><circle cx="1100" cy="230" r="1.5"/></g>
      <path d="M0 330 L120 300 L220 318 L340 280 L460 310 L600 290 L760 316 L900 296 L1040 320 L1180 300 L1320 322
               L1460 300 L1600 318 L1600 540 L0 540 Z" fill="#1A2236"/>
      <g fill="#2B3A5C"><rect x="140" y="420" width="120" height="110"/><rect x="300" y="400" width="90" height="130"/>
        <rect x="1300" y="410" width="130" height="120"/><rect x="1460" y="430" width="100" height="100"/></g>
      <g fill="#FFD9A0" opacity="0.8"><rect x="170" y="450" width="18" height="22" rx="2"/>
        <rect x="320" y="430" width="16" height="20" rx="2"/><rect x="1340" y="440" width="18" height="22" rx="2"/>
        <rect x="1490" y="460" width="16" height="20" rx="2"/></g>
      <rect y="530" width="{W}" height="40" fill="#0B0F18"/>
      {''.join(lamps)}
      <rect y="570" width="{W}" height="{H-570}" fill="#16203A"/>
      {''.join(refl)}
      {waves(600, 7, PAPER, 0.07, step=42, seed=11)}
      {boat(420, 700, 1.15, "#E9E1D4", "#C9C1B4")}
      {boat(1000, 740, 1.3, "#3D4F72", "#E9E1D4", light=False)}
      {boat(1380, 690, 0.95, "#E9E1D4", "#8DA0BF")}"""
    return svg(body, defs)


def sunday_market() -> str:
    """Market stalls with striped awnings in soft morning light; crates of fruit, no people."""
    defs = """
      <linearGradient id="msky" x1="0" y1="0" x2="0" y2="1">
        <stop offset="0" stop-color="#CFDCE6"/><stop offset="1" stop-color="#F6E7D2"/>
      </linearGradient>"""

    def stall(x, w, c1, c2, n=8):
        stripes = "".join(
            f'<rect x="{x + i * w / n:.1f}" y="300" width="{w / n + 0.5:.1f}" height="90" fill="{c1 if i % 2 == 0 else c2}"/>'
            for i in range(n))
        scallops = "".join(
            f'<circle cx="{x + (i + 0.5) * w / n:.1f}" cy="390" r="{w / n / 2:.1f}" fill="{c1 if i % 2 == 0 else c2}"/>'
            for i in range(n))
        fruit = []
        for k, col in enumerate(("#E5482D", "#F0A33A", "#7FA36B", "#E5482D", "#F0C23A")):
            cx = x + 30 + k * (w - 60) / 4
            for j in range(3):
                fruit.append(f'<circle cx="{cx - 14 + j * 14:.0f}" cy="{548 - (j % 2) * 10}" r="11" fill="{col}"/>')
        return (f'<rect x="{x + 14}" y="300" width="8" height="330" fill="{INK}" opacity="0.85"/>'
                f'<rect x="{x + w - 22}" y="300" width="8" height="330" fill="{INK}" opacity="0.85"/>'
                f'<rect x="{x}" y="560" width="{w}" height="70" rx="4" fill="#B88A5E"/>'
                f'<rect x="{x}" y="560" width="{w}" height="10" fill="#8F6743"/>'
                + "".join(fruit) + stripes + scallops +
                f'<rect x="{x - 8}" y="292" width="{w + 16}" height="12" rx="4" fill="{INK}" opacity="0.85"/>')

    body = f"""
      <rect width="{W}" height="{H}" fill="url(#msky)"/>
      <circle cx="1380" cy="150" r="80" fill="#F6D9A8"/>
      <circle cx="1380" cy="150" r="120" fill="#F6D9A8" opacity="0.25"/>
      <g fill="#E4D6C6"><rect x="0" y="170" width="220" height="460"/><rect x="230" y="120" width="170" height="510"/>
        <rect x="1440" y="200" width="160" height="430"/></g>
      <g fill="#D3C3B1"><rect x="40" y="220" width="40" height="56" rx="20"/><rect x="120" y="220" width="40" height="56" rx="20"/>
        <rect x="270" y="170" width="36" height="52" rx="18"/><rect x="330" y="170" width="36" height="52" rx="18"/>
        <rect x="1480" y="250" width="40" height="56" rx="20"/></g>
      <rect y="630" width="{W}" height="{H - 630}" fill="#D9C7B0"/>
      <g fill="#CDB89E">{''.join(f'<rect x="{x}" y="{y}" width="110" height="6" rx="3"/>'
                                 for y in (680, 740, 800, 860) for x in range((y // 3) % 160 - 160, W, 220))}</g>
      {stall(140, 360, VERM, PAPER)}
      {stall(600, 400, "#5B7393", PAPER)}
      {stall(1100, 340, VERM, "#F6E7D2")}
      <ellipse cx="320" cy="640" rx="200" ry="10" fill="{INK}" opacity="0.08"/>
      <ellipse cx="800" cy="640" rx="220" ry="10" fill="{INK}" opacity="0.08"/>
      <ellipse cx="1270" cy="640" rx="190" ry="10" fill="{INK}" opacity="0.08"/>"""
    return svg(body, defs)


if __name__ == "__main__":
    for name, fn in (("lantern-keeper", lantern_keeper), ("harbor-lights", harbor_lights),
                     ("sunday-market", sunday_market)):
        (HERE / f"{name}.svg").write_text(fn())
        print("wrote", HERE / f"{name}.svg")
