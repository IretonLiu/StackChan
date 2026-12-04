#!/usr/bin/env python3
"""Concept study: a pixel-art Kiwi morphs into a cat-eared water bottle.

This generates a visual GIF, not firmware or a scheduled reminder. It uses the
approved native-grid still in previews/water-reminder-study/reference-native.png.
It depends on Pillow and NumPy. The SDF interpolation here is an offline study;
it is not proposed as an on-device algorithm.
"""
from collections import deque
from pathlib import Path
import math

import numpy as np
from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'previews/water-reminder-study'
BASE = OUT / 'reference-native.png'
W, H, SCALE = 53, 40, 6
INK = (7, 16, 24)
BG = (248, 245, 237)
WATER = (63, 150, 196)
WATER_LIGHT = (136, 204, 220)
CAP = (49, 128, 175)


def flood(seed, allowed):
    seen = np.zeros((H,W),dtype=bool)
    q = deque([seed]); seen[seed[1],seed[0]] = True
    while q:
        x,y = q.popleft()
        for nx,ny in ((x-1,y),(x+1,y),(x,y-1),(x,y+1)):
            if 0<=nx<W and 0<=ny<H and allowed[ny,nx] and not seen[ny,nx]:
                seen[ny,nx]=True; q.append((nx,ny))
    return seen


def signed_distance(mask):
    """Offline-only exact distance to opposite-polarity cell centres."""
    yy,xx = np.indices((H,W)); points = np.stack((xx.ravel(),yy.ravel()),axis=1)
    def nearest(target):
        coords = points[target.ravel()]
        out = np.empty(len(points),dtype=np.float32)
        for start in range(0,len(points),128):
            delta = points[start:start+128,None,:] - coords[None,:,:]
            out[start:start+128] = np.sqrt(np.min(np.sum(delta*delta,axis=2),axis=1))
        return out.reshape(H,W)
    return nearest(mask)-nearest(~mask)


def make_body_reference(base):
    rgb=np.asarray(base.convert('RGB'))
    dark=(rgb[:,:,0]<50)&(rgb[:,:,1]<50)&(rgb[:,:,2]<50)
    shell=flood((26,16),dark)
    outside=flood((0,0),~shell)
    return ~outside


def bottle_mask():
    im=Image.new('1',(W,H),0); d=ImageDraw.Draw(im)
    # A broad bottle with distinct shoulders and screw cap, keeping a cat-ear
    # at either shoulder. Coordinates are on the fixed 53x40 logical grid.
    d.rounded_rectangle((15,12,37,36),radius=4,fill=1)
    d.polygon([(15,16),(17,11),(21,9),(22,7),(30,7),(31,9),(35,11),(37,16)],fill=1)
    d.rounded_rectangle((21,3,31,7),radius=1,fill=1)
    d.polygon([(16,15),(16,7),(17,6),(22,11),(23,14)],fill=1)
    d.polygon([(30,14),(32,11),(36,8),(37,8),(36,16)],fill=1)
    return np.asarray(im,dtype=bool)


def oval(width,height):
    mask=Image.new('L',(width,height),0)
    for y in range(height):
        for x in range(width):
            dx=(x+.5-width/2)/(width/2);dy=(y+.5-height/2)/(height/2)
            if dx*dx+dy*dy<=1: mask.putpixel((x,y),255)
    return mask


def smooth(t):
    t=max(0.0,min(1.0,t));return t*t*(3-2*t)


def mix(a,b,t): return a+(b-a)*t


def icons(canvas):
    # Stationary mock indicators, separately composited after Kiwi's motion.
    d=ImageDraw.Draw(canvas); blue=(45,125,190,255); green=(55,145,85,255)
    d.line((5,2,7,2),fill=blue);d.point((4,3),fill=blue);d.point((8,3),fill=blue)
    d.line((5,4,7,4),fill=blue);d.point((6,6),fill=blue)
    d.rectangle((44,2,48,5),outline=green,width=1)
    d.line((49,3,49,4),fill=green);d.rectangle((45,3,46,4),fill=green)


def draw_kiwi(t, seconds, src_sdf, dst_sdf, base):
    t=smooth(t)
    img=Image.new('RGBA',(W,H),(0,0,0,0))
    body=((1-t)*src_sdf+t*dst_sdf)<=0
    img.paste((*INK,255),(0,0),Image.fromarray((body*255).astype('uint8')))
    # Liquid grows into the lower half as the bottle takes shape. It stays
    # behind the eyes and is intentionally blocky, without antialiasing.
    liquid=smooth((t-.45)/.55)
    if liquid>0:
        level=round(9*liquid)
        d=ImageDraw.Draw(img)
        if level:
            d.rounded_rectangle((17,35-level,35,34),radius=2,fill=(*WATER,255))
            if level>=4:
                d.line((19,35-level,32,35-level),fill=(*WATER_LIGHT,255))
    # A colored cap appears on the neck as the silhouette becomes a bottle.
    if t>.70:
        d=ImageDraw.Draw(img); d.rectangle((23,4,29,5),fill=(*CAP,255))
    # Matched oval eyes shrink and travel inwards with the silhouette. Pupils
    # keep their existing inward look; source pixels are taken from the reference.
    for side in (0,1):
        sx=14 if side==0 else 29; tx=19 if side==0 else 28
        x=round(mix(sx,tx,t)); y=round(mix(17,15,t))
        ew=max(1,round(mix(10,7,t)));eh=max(1,round(mix(13,8,t)))
        eye=oval(ew,eh);img.paste((*BG,255),(x,y),eye)
        crop=base.crop((sx,17,sx+10,30)).convert('RGB')
        arr=np.asarray(crop); dark=(arr[:,:,0]<50)&(arr[:,:,1]<50)&(arr[:,:,2]<50)
        pupil=np.zeros((13,10),dtype=np.uint8)
        # Restrict to the pupil area, excluding the black shell around the eye.
        if side==0: pupil[4:10,4:9]=dark[4:10,4:9]*255
        else: pupil[4:10,1:6]=dark[4:10,1:6]*255
        pm=Image.fromarray(pupil).resize((ew,eh),Image.Resampling.NEAREST)
        img.paste((*INK,255),(x,y),pm)
    # Whiskers shift with the changing body, not with screen-space indicators.
    for side in (0,1):
        src=(3,24,13,31) if side==0 else (40,24,50,31)
        crop=base.crop(src).convert('RGB')
        arr=np.asarray(crop);alpha=((arr[:,:,0]<50)&(arr[:,:,1]<50)&(arr[:,:,2]<50)).astype('uint8')*255
        source_x,source_y=src[:2]
        dest_x=round(mix(source_x,7 if side==0 else 37,t))
        dest_y=round(mix(source_y,18,t))
        img.paste((*INK,255),(dest_x,dest_y),Image.fromarray(alpha))
    # Whole pet shakes as one piece; the static indicators are composited later.
    if 2.35<=seconds<4.0:
        envelope=min(1.0,(seconds-2.35)/.22,(4.0-seconds)/.22)
        angle=6.0*max(0.0,envelope)*math.sin((seconds-2.35)*2*math.pi*3.0)
        img=img.rotate(angle,resample=Image.Resampling.NEAREST,center=(26,20))
    return img


def screen(face):
    background=Image.new('RGBA',(W,H),(*BG,255)); background.alpha_composite(face); icons(background)
    scaled=background.convert('RGB').resize((W*SCALE,H*SCALE),Image.Resampling.NEAREST)
    canvas=Image.new('RGB',(320,240),BG);canvas.paste(scaled,(1,0))
    # Subtle 1 physical-pixel screen-space grid as in the current face study.
    overlay=Image.blend(canvas,Image.new('RGB',canvas.size,(96,100,100)),.25)
    mask=Image.new('L',canvas.size,0);d=ImageDraw.Draw(mask)
    for x in range(1,320,6): d.line((x,0,x,239),fill=255)
    for y in range(0,240,6): d.line((0,y,319,y),fill=255)
    canvas.paste(overlay,mask=mask)
    return canvas


def main():
    OUT.mkdir(parents=True,exist_ok=True)
    base=Image.open(BASE).convert('RGB'); assert base.size==(W,H)
    src_sdf=signed_distance(make_body_reference(base)); dst_sdf=signed_distance(bottle_mask())
    fps=20; count=140; frames=[]
    for i in range(count):
        sec=i/fps
        if sec<.85: morph=0
        elif sec<2.15: morph=(sec-.85)/1.30
        elif sec<4.35: morph=1
        elif sec<5.65: morph=1-(sec-4.35)/1.30
        else: morph=0
        face=draw_kiwi(morph,sec,src_sdf,dst_sdf,base)
        frames.append(screen(face))
    frames[0].save(OUT/'water-bottle-morph.gif',save_all=True,append_images=frames[1:],duration=50,loop=0,disposal=2,optimize=True)
    selected=[0,25,38,50,59,70,87,103,120]
    sheet=Image.new('RGB',(3*320+80,3*240+130),'#e7e5e0');d=ImageDraw.Draw(sheet)
    font=ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',15)
    for n,i in enumerate(selected):
        x=20+(n%3)*340;y=30+(n//3)*270
        d.text((x,y-20),f'{i/fps:.2f}s',font=font,fill='#22252a');sheet.paste(frames[i],(x,y))
    sheet.save(OUT/'water-bottle-frames.png')
    frames[50].save(OUT/'water-bottle-still.png')
    print(f'Wrote study to {OUT}')


if __name__=='__main__': main()
