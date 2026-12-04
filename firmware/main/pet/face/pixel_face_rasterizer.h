/* SPDX-License-Identifier: MIT */
#pragma once

#include "face_pixel_compositor.h"
#include "glyph_paths.h"
#include "pixel_grid.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>

namespace pet::face {

/** Bounded low-resolution rasterizer. Geometry remains in design coordinates;
 * every output sample uses the same stationary screen grid. Known authored
 * eye/pupil/whisker node identities get pixel-aware geometry; unknown scenes
 * remain generic. No per-frame image scaling or edge antialiasing is used. */
class PixelFaceRasterizer {
public:
    using Frame = std::array<uint16_t, PixelGrid::kCount>;

    bool render(const FaceDrawing& drawing, Frame& output)
    {
        if (drawing.path_count == 0 || drawing.path_count > kMaxFacePaths) return false;
        uint8_t shell = drawing.path_count;
        for (uint8_t i=0; i<drawing.path_count; ++i) {
            if (!drawing.paths[i].masked_occluder) { shell=i; break; }
        }
        if (shell == drawing.path_count) return false;
        output.fill(packRgb565(drawing.background));
        shell_.fill(0);
        for (auto& m : eyes_) m.fill(0);
        eye_box_ = {};
        eye_bounds_ = {};
        if (!scan(drawing.paths[shell], [&](int i) { shell_[i]=1; })) return false;
        for (uint8_t i=0; i<drawing.path_count; ++i) {
            const int side=eyeSide(drawing.paths[i].node_id);
            if (side<0 || !drawing.paths[i].style.fill || drawing.paths[i].style.opacity<=0) continue;
            Bounds b{};
            if (!bounds(drawing.paths[i],b)) return false;
            eye_box_[side]=box(b);
            if (!eye_box_[side].valid) return false;
            eye_bounds_[side]=b;
            fillEllipse(eye_box_[side],eyes_[side]);
        }
        std::array<uint8_t,kMaxFacePaths> order{};
        for (uint8_t i=0;i<drawing.path_count;++i) {
            uint8_t j=i;
            while (j>0 && drawing.paths[order[j-1]].layer>drawing.paths[i].layer) {
                order[j]=order[j-1]; --j;
            }
            order[j]=i;
        }
        const Color face_color=drawing.paths[shell].style.color;
        for (uint8_t n=0;n<drawing.path_count;++n) {
            const FacePath& path=drawing.paths[order[n]];
            if (!path.style.fill || path.style.opacity<=0.0f) continue;
            const Color color=path.masked_occluder ? face_color : path.style.color;
            const uint16_t packed=packRgb565(color);
            const bool opaque=path.style.opacity>=1.0f;
            auto paint=[&](int i) {
                output[i]=opaque ? packed : sourceOverRgb565(color,path.style.opacity,output[i]);
            };
            if (path.masked_occluder) {
                if (!paintOccluder(path,drawing.pixel_widen_happy_eyes,paint)) return false;
                continue;
            }
            const int eye=eyeSide(path.node_id);
            const int pupil=pupilSide(path.node_id);
            if (eye>=0) {
                for (int i=0;i<PixelGrid::kCount;++i) if (eyes_[eye][i]) paint(i);
            } else if (pupil>=0 && eye_box_[pupil].valid) {
                if (!paintPupil(path,pupil,paint)) return false;
            } else if (isWhisker(path.node_id)) {
                if (!paintWhisker(path,paint)) return false;
            } else {
                if (!scan(path,paint)) return false;
            }
        }
        return true;
    }

private:
    struct Segment { Vec2 a{},b{}; };
    struct Bounds { float x0=0,y0=0,x1=0,y1=0; bool valid=false; };
    struct Box { int x=0,y=0,w=0,h=0; bool valid=false; };
    using Mask=std::array<uint8_t,PixelGrid::kCount>;
    static constexpr int kSteps=12;
    static constexpr size_t kMaxSegments=kMaxPathCommands*kSteps;
    Mask shell_{}, temporary_{}, painted_{};
    std::array<Mask,2> eyes_{};
    std::array<Box,2> eye_box_{};
    std::array<Bounds,2> eye_bounds_{};

    static bool same(const char* a,const char* b) { return a && std::strcmp(a,b)==0; }
    static int eyeSide(const char* id) { return same(id,"left-eye") ? 0 : same(id,"right-eye") ? 1 : -1; }
    static int pupilSide(const char* id) { return same(id,"left-pupil") ? 0 : same(id,"right-pupil") ? 1 : -1; }
    static bool isWhisker(const char* id)
    {
        return same(id,"left-upper-whisker") || same(id,"left-lower-whisker") ||
               same(id,"right-upper-whisker") || same(id,"right-lower-whisker");
    }
    static Vec2 cubic(Vec2 a,Vec2 b,Vec2 c,Vec2 d,float t)
    {
        const float u=1-t;
        return {u*u*u*a.x+3*u*u*t*b.x+3*u*t*t*c.x+t*t*t*d.x,
                u*u*u*a.y+3*u*u*t*b.y+3*u*t*t*c.y+t*t*t*d.y};
    }
    static bool segments(const FacePath& path,std::array<Segment,kMaxSegments>& out,size_t& count)
    {
        if (path.command_count>kMaxPathCommands) return false;
        count=0; Vec2 current{},start{}; bool open=false;
        auto append=[&](Vec2 a,Vec2 b) {
            if(count>=out.size() || !std::isfinite(a.x) || !std::isfinite(a.y) ||
               !std::isfinite(b.x) || !std::isfinite(b.y) ||
               std::fabs(a.x)>32768 || std::fabs(a.y)>32768 ||
               std::fabs(b.x)>32768 || std::fabs(b.y)>32768) return false;
            out[count++]={a,b}; return true;
        };
        for(uint8_t i=0;i<path.command_count;++i) {
            const auto& c=path.commands[i];
            switch(c.type) {
            case PathCommandType::Move: current=start=c.first;open=true;break;
            case PathCommandType::Line:
                if(!open || !append(current,c.first)) return false;
                current=c.first; break;
            case PathCommandType::Cubic: {
                if(!open) return false;
                const Vec2 origin=current;
                for(int s=1;s<=kSteps;++s) {
                    const Vec2 next=cubic(origin,c.first,c.second,c.end,float(s)/kSteps);
                    if(!append(current,next)) return false;
                    current=next;
                }
                break;
            }
            case PathCommandType::Close:
                if(open && !append(current,start)) return false;
                open=false; break;
            default:return false;
            }
        }
        return true;
    }
    static bool bounds(const FacePath& path,Bounds& b)
    {
        std::array<Segment,kMaxSegments> data{}; size_t count=0;
        if(!segments(path,data,count)) return false;
        b={};
        for(size_t i=0;i<count;++i) for(Vec2 p:{data[i].a,data[i].b}) {
            if(!b.valid) { b={p.x,p.y,p.x,p.y,true}; }
            else { b.x0=std::min(b.x0,p.x);b.y0=std::min(b.y0,p.y);
                   b.x1=std::max(b.x1,p.x);b.y1=std::max(b.y1,p.y); }
        }
        return b.valid;
    }
    static Box box(const Bounds& b)
    {
        if(!b.valid || b.x1<=b.x0 || b.y1<=b.y0 ||
           b.x1-b.x0>PixelGrid::kScreenWidth*2 || b.y1-b.y0>PixelGrid::kScreenHeight*2) return {};
        return {int(std::lround(b.x0/PixelGrid::kScale)),int(std::lround(b.y0/PixelGrid::kScale)),
                std::max(1,int(std::lround((b.x1-b.x0)/PixelGrid::kScale))),
                std::max(1,int(std::lround((b.y1-b.y0)/PixelGrid::kScale))),true};
    }
    static bool ellipseCell(int x,int y,int w,int h)
    {
        const float dx=(x+.5f-w*.5f)/(w*.5f),dy=(y+.5f-h*.5f)/(h*.5f);
        return dx*dx+dy*dy<=1.0f;
    }
    static void fillEllipse(Box b,Mask& mask)
    {
        for(int y=0;y<b.h;++y) for(int x=0;x<b.w;++x) {
            const int gx=b.x+x,gy=b.y+y;
            if(gx>=0 && gx<PixelGrid::kWidth && gy>=0 && gy<PixelGrid::kHeight && ellipseCell(x,y,b.w,b.h))
                mask[gy*PixelGrid::kWidth+gx]=1;
        }
    }
    template<class Paint> bool paintPupil(const FacePath& path,int side,Paint paint)
    {
        Bounds b{}; if(!bounds(path,b)) return false;
        const Box eye=eye_box_[side];
        int pw=std::max(1,int(std::lround((b.x1-b.x0)/PixelGrid::kScale)));
        int ph=std::max(1,int(std::lround((b.y1-b.y0)/PixelGrid::kScale)));
        pw=std::min(pw,eye.w);ph=std::min(ph,eye.h);
        // Position from the authored pupil centre relative to its adapted eye.
        const Bounds eb=eye_bounds_[side];
        const float dx=((b.x0+b.x1)-(eb.x0+eb.x1))*.5f/PixelGrid::kScale;
        const float dy=((b.y0+b.y1)-(eb.y0+eb.y1))*.5f/PixelGrid::kScale;
        const int target_x=int(std::lround(eye.x+(eye.w-pw)*.5f+dx));
        const int target_y=eye.y+(eye.h-ph)/2+int(std::lround(dy));
        while(pw>0 && ph>0) {
            int best_x=0,best_y=0,best=0x7fffffff; bool found=false;
            for(int y=eye.y;y<=eye.y+eye.h-ph;++y) for(int x=eye.x;x<=eye.x+eye.w-pw;++x) {
                bool fits=true;
                for(int yy=0;yy<ph && fits;++yy) for(int xx=0;xx<pw;++xx) {
                    if(!ellipseCell(xx,yy,pw,ph)) continue;
                    const int gx=x+xx,gy=y+yy;
                    if(gx<0 || gx>=PixelGrid::kWidth || gy<0 || gy>=PixelGrid::kHeight || !eyes_[side][gy*PixelGrid::kWidth+gx]) { fits=false;break; }
                }
                const int dx=x-target_x,dy=y-target_y,distance=dx*dx+dy*dy;
                if(fits && distance<best) {found=true;best=distance;best_x=x;best_y=y;}
            }
            if(found) {
                for(int yy=0;yy<ph;++yy) for(int xx=0;xx<pw;++xx)
                    if(ellipseCell(xx,yy,pw,ph)) paint((best_y+yy)*PixelGrid::kWidth+best_x+xx);
                return true;
            }
            --pw;--ph;
        }
        return true;
    }
    template<class Paint> static bool paintWhisker(const FacePath& path,Paint paint)
    {
        Bounds b{}; if(!bounds(path,b)) return false;
        const bool left=std::strncmp(path.node_id,"left-",5)==0;
        const bool upper=std::strstr(path.node_id,"-upper-")!=nullptr;
        int x0=int(std::floor(b.x0/PixelGrid::kScale)),x1=int(std::floor(b.x1/PixelGrid::kScale));
        const int center=int(std::lround((b.y0+b.y1)*.5f/PixelGrid::kScale-.5f));
        const int outer=center+(upper?-1:1),inner=center;
        const int width=std::max(1,x1-x0);
        for(int x=x0;x<=x1;++x) {
            const int d=left ? x-x0 : x1-x;
            const int y=d*2<width ? outer : inner;
            if(x>=0 && x<PixelGrid::kWidth && y>=0 && y<PixelGrid::kHeight) paint(y*PixelGrid::kWidth+x);
        }
        return true;
    }
    template<class Paint> bool paintOccluder(const FacePath& path,bool widen_happy,Paint paint)
    {
        temporary_.fill(0);
        painted_.fill(0);
        // Move only the lower lids down one logical row for the happy goal.
        // The source paths and smooth renderer remain untouched; other goals,
        // including the ordinary blink, retain the original mask positions.
        const bool shift = widen_happy &&
            (same(path.node_id,"left-lower-eyelid-mask") || same(path.node_id,"right-lower-eyelid-mask"));
        if(!scan(path,[&](int i){
            const int moved=i+(shift ? PixelGrid::kWidth : 0);
            if(moved<PixelGrid::kCount) temporary_[moved]=1;
        })) return false;
        // Adjacent samples cover adapted eye edges. The final two oval rows
        // retain their contour, avoiding over-expansion seen in the study.
        for(int i=0;i<PixelGrid::kCount;++i) {
            const int x=i%PixelGrid::kWidth,y=i/PixelGrid::kWidth;
            bool covered=temporary_[i]!=0;
            for(int side=0;side<2 && !covered;++side) if(eyes_[side][i] && y<eye_box_[side].y+eye_box_[side].h-2) {
                covered=(x>0 && temporary_[i-1]) || (x+1<PixelGrid::kWidth && temporary_[i+1]);
            }
            if(covered && (shell_[i] || eyes_[0][i] || eyes_[1][i])) { paint(i); painted_[i]=1; }
        }
        // When an actual lid mask covers almost all of an adapted eye, fill
        // the final few boundary cells too. This is pose-driven, not tied to
        // a timestamp or animation name; fractional lid opacity is preserved.
        for(int side=0;side<2;++side) {
            int total=0,covered=0;
            for(int i=0;i<PixelGrid::kCount;++i) if(eyes_[side][i]) {++total;if(temporary_[i]) ++covered;}
            if(total && covered*100>=total*90)
                for(int i=0;i<PixelGrid::kCount;++i) if(eyes_[side][i] && !painted_[i]) paint(i);
        }
        return true;
    }
    template<class Paint> static bool scan(const FacePath& path,Paint paint)
    {
        if(!path.style.fill || path.style.opacity<=0.0f) return true;
        std::array<Segment,kMaxSegments> data{};size_t count=0;
        if(!segments(path,data,count)) return false;
        std::array<float,kMaxSegments> intersections{};
        for(int y=0;y<PixelGrid::kHeight;++y) {
            const float sy=PixelGrid::designY(y);size_t found=0;
            for(size_t s=0;s<count;++s) {
                const auto& edge=data[s];
                if((edge.a.y>sy)==(edge.b.y>sy)) continue;
                const float x=edge.a.x+(edge.b.x-edge.a.x)*(sy-edge.a.y)/(edge.b.y-edge.a.y);
                if(!std::isfinite(x) || found>=intersections.size()) return false;
                size_t j=found++;while(j>0 && intersections[j-1]>x) {intersections[j]=intersections[j-1];--j;}intersections[j]=x;
            }
            for(size_t j=0;j+1<found;j+=2) {
                // Search the exact sample centres instead of testing all 53
                // cells or using a reciprocal that can round at boundaries.
                const int first=PixelGrid::firstSampleAtOrAfter(intersections[j]);
                const int end=PixelGrid::firstSampleAtOrAfter(intersections[j+1]);
                for(int x=first;x<end;++x) paint(y*PixelGrid::kWidth+x);
            }
        }
        return true;
    }
};

} // namespace pet::face
