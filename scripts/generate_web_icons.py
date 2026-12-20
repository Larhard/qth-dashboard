#!/usr/bin/env python3
"""
Generates the web planner's icons from the Android app icon, so both look the same.

Sources (see flutter_launcher_icons in pubspec.yaml):
  assets/icon/app_icon.png     flat icon (legacy Android launcher)
  assets/icon/app_icon_fg.png  adaptive-icon foreground, drawn on #0A0F1E

Outputs:
  web/favicon.png                     64x64 (browsers scale it down)
  web/icons/Icon-192.png, Icon-512.png  flat icon
  web/icons/Icon-maskable-*.png         adaptive foreground on the navy
                                        background (same safe zone as Android)

Run after changing the app icon:
    python scripts/generate_web_icons.py
"""
import os
from PIL import Image

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
BG = (0x0A, 0x0F, 0x1E, 255)  # adaptive_icon_background in pubspec.yaml


def path(*p):
    return os.path.join(ROOT, *p)


def main():
    flat = Image.open(path('assets', 'icon', 'app_icon.png')).convert('RGBA')
    fg = Image.open(path('assets', 'icon', 'app_icon_fg.png')).convert('RGBA')
    adaptive = Image.new('RGBA', fg.size, BG)
    adaptive.alpha_composite(fg)

    def save(img, size, *out):
        img.resize((size, size), Image.LANCZOS).save(path(*out), optimize=True)
        print('wrote', '/'.join(out))

    save(flat, 64, 'web', 'favicon.png')
    save(flat, 192, 'web', 'icons', 'Icon-192.png')
    save(flat, 512, 'web', 'icons', 'Icon-512.png')
    save(adaptive, 192, 'web', 'icons', 'Icon-maskable-192.png')
    save(adaptive, 512, 'web', 'icons', 'Icon-maskable-512.png')


if __name__ == '__main__':
    main()
