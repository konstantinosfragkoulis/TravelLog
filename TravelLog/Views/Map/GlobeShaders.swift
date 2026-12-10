//
//  GlobeShaders.swift
//  TravelLog
//
//  The globe's Metal shaders, compiled at runtime from source (once per
//  launch, off the main thread), so the project needs no Metal toolchain.
//  `GlobeUniforms` in GlobeRenderer.swift mirrors `Uniforms` here field for
//  field.
//
//  Two passes: the border segments as anti-aliased screen-space quads into
//  a coverage texture (max blending, so joins never double up), then one
//  full-screen triangle that ray-casts the sphere (or inverts Mercator
//  for the flat map), samples the Earth and the fill mask and lays the
//  borders, the atmosphere and the background over it.
//

nonisolated enum GlobeShaders {
    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float4 eyePosition;     // xyz in Earth radii; w: 0 globe, 1 flat
        float4 eyeRight;
        float4 eyeUp;
        float4 eyeForward;
        float4 viewport;        // width, height (px), focal (px), pixels per radian at the centre
        float4 flatFrame;       // plane centre x, y, pixels per plane unit, unused
        float4 fill;            // rgb, opacity
        float4 stroke;          // rgb, opacity
        float4 atmosphere;      // rgb, rim width in Earth radii
        float4 shading;         // outer glow, inner rim, limb floor, border half width (px)
        float4 backgroundTop;   // rgb
        float4 backgroundBottom;
        float4 textures;        // earth width, mask width (texels), mask present, unused
        float4 border;          // every country's border and coast: rgb, opacity
    };

    // One line layer and the stroke target channel it writes.
    struct StrokeLayer {
        float4 channel;
        float halfWidth;        // px
        float minRingPixels;    // rings smaller than this draw no border
        float2 unused;
    };

    // Mercator's square cut: y = ±π at latitude ±85.05°.
    constant float MAX_Y = 3.14159265;
    constant float MAX_LAT = 1.48442223;

    float3 spherePoint(float2 lonLat) {
        float c = cos(lonLat.y);
        return float3(c * sin(lonLat.x), sin(lonLat.y), c * cos(lonLat.x));
    }

    float2 flatForward(float2 lonLat) {
        float lat = clamp(lonLat.y, -MAX_LAT, MAX_LAT);
        return float2(lonLat.x, log(tan(M_PI_F * 0.25 + lat * 0.5)));
    }

    // Plane point to (lon, lat); z is the plane x per radian of longitude.
    float3 flatInverse(float2 q) {
        float y = clamp(q.y, -MAX_Y, MAX_Y);
        return float3(q.x, 2.0 * atan(exp(y)) - M_PI_F * 0.5, 1.0);
    }

    // Screen position (px, y down) and visibility (> 0 on the near side).
    float3 project(float2 lonLat, constant Uniforms &u) {
        if (u.eyePosition.w < 0.5) {
            float3 p = spherePoint(lonLat);
            float3 d = p - u.eyePosition.xyz;
            float z = max(dot(d, u.eyeForward.xyz), 1e-4);
            float2 s = float2(u.viewport.x * 0.5 + dot(d, u.eyeRight.xyz) / z * u.viewport.z,
                              u.viewport.y * 0.5 - dot(d, u.eyeUp.xyz) / z * u.viewport.z);
            // Cosine of the view angle at the point: 0 on the limb, negative behind it.
            return float3(s, dot(p, normalize(u.eyePosition.xyz - p)));
        }
        float2 q = flatForward(lonLat);
        return float3(u.viewport.x * 0.5 + (q.x - u.flatFrame.x) * u.flatFrame.z,
                      u.viewport.y * 0.5 - (q.y - u.flatFrame.y) * u.flatFrame.z, 1.0);
    }

    struct StrokeOut {
        float4 position [[position]];
        float across;
        float visible;
    };

    vertex StrokeOut strokeVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                  const device float4 *segments [[buffer(0)]],
                                  constant Uniforms &u [[buffer(1)]],
                                  const device float *ringSizes [[buffer(2)]],
                                  constant StrokeLayer &layer [[buffer(3)]]) {
        float4 segment = segments[iid];
        // A ring under the layer's size across (an islet over a whole Earth) keeps its
        // fill but draws no border, which would only blot it.
        bool tiny = ringSizes[iid] * u.viewport.w < layer.minRingPixels;
        float3 a = project(segment.xy, u), b = project(segment.zw, u);
        bool atEnd = vid >= 2;
        float side = (vid & 1) ? 1.0 : -1.0;
        float2 delta = b.xy - a.xy;
        float len = length(delta);
        float2 along = len > 1e-4 ? delta / len : float2(1, 0);
        float2 normal = float2(-along.y, along.x);
        float halfWidth = layer.halfWidth;
        float reach = halfWidth + 1.0;
        float3 end = atEnd ? b : a;
        // Square caps half a line wide close every join; max blending keeps
        // the overlap from darkening.
        float2 pos = end.xy + normal * side * reach + along * (atEnd ? halfWidth : -halfWidth);
        StrokeOut out;
        out.position = float4(pos.x / u.viewport.x * 2 - 1, 1 - pos.y / u.viewport.y * 2, 0, 1);
        bool wraps = u.eyePosition.w > 0.5 && abs(segment.x - segment.z) > M_PI_F;
        if (tiny || wraps || (a.z < 0 && b.z < 0)) {
            out.position = float4(-2, -2, 0, 1);
        }
        out.across = side * reach;
        out.visible = end.z;
        return out;
    }

    fragment float4 strokeFragment(StrokeOut in [[stage_in]], constant Uniforms &u [[buffer(1)]],
                                   constant StrokeLayer &layer [[buffer(3)]]) {
        float coverage = clamp(layer.halfWidth + 0.5 - abs(in.across), 0.0, 1.0);
        // Borders fade out toward the limb, where they foreshorten into a smear.
        float limb = smoothstep(0.0, 0.2, in.visible);
        return layer.channel * (coverage * limb);
    }

    struct ScreenOut {
        float4 position [[position]];
    };

    vertex ScreenOut screenVertex(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        ScreenOut out;
        out.position = float4(p * 2 - 1, 0, 1);
        return out;
    }

    fragment float4 globeFragment(ScreenOut in [[stage_in]],
                                  constant Uniforms &u [[buffer(0)]],
                                  texture2d<float> earth [[texture(0)]],
                                  texture2d<float> mask [[texture(1)]],
                                  texture2d<float> strokes [[texture(2)]],
                                  sampler linear [[sampler(0)]]) {
        float2 px = in.position.xy;
        float3 background = mix(u.backgroundTop.rgb, u.backgroundBottom.rgb, saturate(px.y / u.viewport.y));
        float2 lonLat;
        float inside, shade = 1.0, rim = 0.0, glow = 0.0;

        if (u.eyePosition.w < 0.5) {
            float2 plane = float2(px.x - u.viewport.x * 0.5, u.viewport.y * 0.5 - px.y) / u.viewport.z;
            float3 dir = normalize(u.eyeForward.xyz + u.eyeRight.xyz * plane.x + u.eyeUp.xyz * plane.y);
            float3 eye = u.eyePosition.xyz;
            float b = dot(eye, dir);
            float closest = sqrt(max(dot(eye, eye) - b * b, 0.0));
            float disc = b * b - (dot(eye, eye) - 1.0);
            // Off the disc, sample at the tangent point so derivatives stay smooth at the edge.
            float3 hit = normalize(eye + dir * (-b - sqrt(max(disc, 0.0))));
            float mu = saturate(dot(hit, -dir));
            lonLat = float2(atan2(hit.x, hit.z), asin(clamp(hit.y, -1.0, 1.0)));
            inside = saturate((1.0 - closest) / max(fwidth(closest), 1e-6) + 0.5);
            shade = mix(u.shading.z, 1.0, saturate(mu / 0.55));
            rim = pow(1.0 - mu, 4.0) * u.shading.y;
            glow = u.shading.x * exp(-max(closest - 1.0, 0.0) / u.atmosphere.w);
        } else {
            float2 q = u.flatFrame.xy + float2(px.x - u.viewport.x * 0.5, u.viewport.y * 0.5 - px.y) / u.flatFrame.z;
            float3 inverse = flatInverse(q);
            float edgeX = (M_PI_F - abs(inverse.x)) * inverse.z * u.flatFrame.z;
            float edgeY = (MAX_Y - abs(q.y)) * u.flatFrame.z;
            inside = saturate(min(edgeX, edgeY) + 0.5);
            lonLat = float2(clamp(inverse.x, -M_PI_F, M_PI_F), inverse.y);
        }

        float2 uv = float2(lonLat.x / (2.0 * M_PI_F) + 0.5, 0.5 - lonLat.y / M_PI_F);
        // The seam at ±180°: take the u derivative from a copy of u that is
        // continuous there, so the mip level stays right along it.
        float2 dx = dfdx(uv), dy = dfdy(uv);
        float shifted = fract(uv.x + 0.5);
        float sdx = dfdx(shifted), sdy = dfdy(shifted);
        if (abs(sdx) < abs(dx.x)) { dx.x = sdx; }
        if (abs(sdy) < abs(dy.x)) { dy.x = sdy; }
        float3 color = earth.sample(linear, uv, gradient2d(dx, dy)).rgb * shade;
        float2 lines = strokes.read(uint2(px)).rg;
        // Every country's border and coast, under the visited fill so the
        // fill tints its own borders too.
        color = mix(color, u.border.rgb * shade, u.border.a * lines.g);

        if (u.textures.z > 0.5) {
            float m = mask.sample(linear, uv, gradient2d(dx, dy)).r;
            // The bilinear ramp is re-sharpened around its 0.5 crossing (the
            // coast): one screen pixel wide when magnified, and never softer
            // than half the ramp when minified, so sea between islands stays
            // clear instead of taking a tint averaged from them.
            float texels = max(length(dx * u.textures.y * float2(1, 0.5)), length(dy * u.textures.y * float2(1, 0.5)));
            float halfRamp = clamp(0.5 * texels, 0.02, 0.25);
            float fillAmount = saturate((m - 0.5) / (2.0 * halfRamp) + 0.5);
            color = mix(color, u.fill.rgb, u.fill.a * fillAmount);
        }
        color = mix(color, u.stroke.rgb, u.stroke.a * lines.r);
        // Mixed, not added, so the same rim reads on a dark and a light background.
        color = mix(color, u.atmosphere.rgb, saturate(rim));
        float3 outside = mix(background, u.atmosphere.rgb, saturate(glow));
        return float4(mix(outside, color, inside), 1.0);
    }
    """#
}
