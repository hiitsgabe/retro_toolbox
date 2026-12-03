"""Retro Toolbox-branded screen for Ken Griffey Jr.'s Winning Run (SNES): the
title picture, the library's one `image_slots` entry. The art names the
update by its season ('2026'), never as one of Nintendo's games.

The size comes from the library's `kgj_wr_snes.screens.SLOTS` at run time.
The whole picture is the slot's (PRESS START and the credits are sprites the
game draws over its lower third), so it stays a stadium: crowd, outfield
wall, grass, with the app's logo and the season on the grass at the bottom
left, clear of the credits' lines on the right.
"""
from iss_art import DEEP, LIGHT, PURPLE, _logo, _text, _vertical, render_slots, season_mark

PACKAGE = 'kgj_wr_snes'

GRASS = (46, 120, 56, 255)
STRIPE = (56, 136, 64, 255)
DIRT = (176, 120, 72, 255)
CROWD = ((74, 58, 120, 255), (120, 104, 168, 255))

#: (x, y, w, h) of what each painter draws beyond its background.
CONTENT = {
    'title': [(2, 140, 92, 26)],
}


def _mark(season):
    """'2026': the MLB season, whatever the rosters file calls its league."""
    return season_mark('MLB', season, 'BASEBALL')


def _title(img, league, season, slot):
    """Crowd, outfield wall, warning track and grass, with the app's logo and
    the season on the grass, left of where the game writes its credits."""
    from PIL import ImageDraw
    draw = ImageDraw.Draw(img)
    draw.rectangle((0, 0, img.width, 47), fill=DEEP)
    for row, y in enumerate(range(4, 46, 6)):  # the crowd: heads in rows
        for x in range((row % 2) * 4, img.width, 8):
            draw.ellipse((x, y, x + 4, y + 4), fill=CROWD[row % 2])
    draw.rectangle((0, 48, img.width, 51), fill=LIGHT)  # the wall's padding
    _vertical(img, 52, 120, PURPLE, DEEP)
    draw.rectangle((0, 120, img.width, 127), fill=DIRT)
    draw.rectangle((0, 128, img.width, img.height), fill=GRASS)
    for x in range(0, img.width, 32):  # mown stripes
        draw.rectangle((x, 128, x + 15, img.height), fill=STRIPE)
    x, y, w, h = CONTENT['title'][0]
    _logo(img, x + h // 2, y + h // 2, h)
    rest = w - h - 2
    _text(img, x + h + 2 + rest // 2, y + 8, _mark(season), 16, max_w=rest)
    _text(img, x + h + 2 + rest // 2, y + 20, 'ROSTERS', 9, fill=LIGHT, stroke=DEEP, max_w=rest)


_PAINTERS = {'title': _title}


def render_default_images(league, season, out_dir):
    """Write `<out_dir>/title.png`; returns {slot: path}."""
    return render_slots(PACKAGE, _PAINTERS, league, season, out_dir)
