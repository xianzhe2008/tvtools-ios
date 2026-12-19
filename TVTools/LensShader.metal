#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// 液态玻璃透镜折射：只作用于底栏图标层（小区域），透镜内轻微放大，
// 边缘做 RGB 色散模拟折射。iOS 17+ layerEffect，部署目标 iOS 18 可用。
// strength 0 = 无效果（Reduce Motion / 降级时传 0）。
[[ stitchable ]]
half4 lensRefraction(float2 position, SwiftUI::Layer layer,
                     float2 center, float2 lensSize, float strength) {
    if (strength <= 0.001) {
        return layer.sample(position);
    }
    float2 halfSize = max(lensSize * 0.5, float2(1.0));
    float2 rel = (position - center) / halfSize;
    float d = length(rel);
    if (d >= 1.15) {
        return layer.sample(position);
    }
    // 透镜内采样点向中心收缩 = 放大；越靠中心放大越明显，边缘平滑归零
    float falloff = 1.0 - smoothstep(0.0, 1.0, d);
    float magnify = 1.0 - 0.20 * strength * falloff;
    float2 samplePos = center + (position - center) * magnify;
    // 边缘色散：靠近透镜边缘时 RGB 沿径向错开采样
    float edge = smoothstep(0.65, 1.0, d) * (1.0 - smoothstep(1.0, 1.15, d));
    float2 dir = d > 0.001 ? normalize(position - center) : float2(0.0);
    float2 chroma = dir * (2.2 * strength * edge);
    half4 c = layer.sample(samplePos);
    c.r = layer.sample(samplePos + chroma).r;
    c.b = layer.sample(samplePos - chroma).b;
    return c;
}
