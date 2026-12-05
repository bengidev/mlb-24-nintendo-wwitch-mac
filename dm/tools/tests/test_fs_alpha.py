"""Tests for dmsh_build.fs_alpha and dmsh_fetch.variant alpha-test boundary handling."""
import ast
from pathlib import Path
import re
import unittest

REPO = Path(__file__).resolve().parents[3]
TOOLS = REPO / 'dm/gfx/tools'
import sys
sys.path.insert(0, str(TOOLS))
import dmsh_fetch  # noqa: E402


def load_fs_alpha():
    src = (TOOLS / 'dmsh_build.py').read_text(encoding='utf-8')
    tree = ast.parse(src)
    fn = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == 'fs_alpha')
    seg = ast.get_source_segment(src, fn)
    ns = {'re': re}
    exec(seg, ns)
    return ns['fs_alpha']


BASE_PARAMS = '''#include <metal_stdlib>
using namespace metal;
struct main0_out
{
    float4 m_0 [[color(0)]];
};
struct main0_in
{
    float4 a [[user(locn0)]];
};
fragment main0_out main0(main0_in in [[stage_in]], constant uint4& buf [[buffer(0)]])
{
    main0_out out = {};
    if (in.a.x > 0.0)
    {
        out.m_0 = float4(1.0, 0.0, 0.0, 0.25);
        return out;
    }
    out.m_0 = float4(0.0, 1.0, 0.0, 0.75);
    return out;
}
'''


class FsAlphaTests(unittest.TestCase):
    def test_standard_params_and_multi_return(self):
        fs_alpha = load_fs_alpha()
        out = fs_alpha(BASE_PARAMS)
        self.assertIsNotNone(out)
        self.assertIn('struct dm_alpha_t { uint func; float ref; };', out)
        self.assertIn('fragment main0_out main0_a(main0_in in [[stage_in]], constant uint4& buf [[buffer(0)]], constant dm_alpha_t& dm_at [[buffer(30)]])\n{', out)
        self.assertEqual(out.count('discard_fragment()'), 2)
        self.assertIn('out.m_0.w', out)

    def test_zero_params_and_early_fragment_tests_stripped(self):
        fs_alpha = load_fs_alpha()
        src = (
            'struct main0_out\n{\n    float4 m_1 [[color(0)]];\n};\n\n'
            '[[early_fragment_tests]] fragment main0_out main0()\n{\n'
            '    main0_out out = {};\n    out.m_1 = float4(0.5);\n    return out;\n}\n'
        )
        out = fs_alpha(src)
        self.assertIsNotNone(out)
        self.assertNotIn('early_fragment_tests', out)
        self.assertIn('fragment main0_out main0_a(constant dm_alpha_t& dm_at [[buffer(30)]])\n{', out)

    def test_non_float4_or_missing_color0_returns_none(self):
        fs_alpha = load_fs_alpha()
        uint_src = 'struct main0_out\n{\n    uint4 m_0 [[color(0)]];\n};\nfragment main0_out main0()\n{\n    main0_out out = {};\n    return out;\n}\n'
        depth_only = 'fragment void main0()\n{\n}\n'
        self.assertIsNone(fs_alpha(uint_src))
        self.assertIsNone(fs_alpha(depth_only))

    def test_fetch_variant_strips_alpha_suffix(self):
        fs_alpha = load_fs_alpha()
        src = (
            '#include <metal_stdlib>\nusing namespace metal;\n'
            'struct spvDescriptorSetBuffer0 {\n    texture2d<float> t [[id(0)]];\n    sampler tSmplr [[id(1)]];\n};\n'
            'struct main0_out\n{\n    float4 m_0 [[color(0)]];\n};\n'
            'struct main0_in\n{\n    float4 m_1 [[user(locn0)]];\n};\n'
            'fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])\n{\n'
            '    main0_out out = {};\n'
            '    float _1 = in.m_1.x;\n    float _2 = in.m_1.y;\n    float2 _3 = float2(_1, _2);\n'
            '    out.m_0 = spvDescriptorSet0.t.sample(spvDescriptorSet0.tSmplr, select(_3, float2(0.0), isnan(_3)));\n'
            '    return out;\n}\n'
        )
        combined = src + fs_alpha(src)
        bindings = [{'kind': 'tex', 'msl_name': 't', 'reg': 0}]
        var, meta = dmsh_fetch.variant(combined, bindings)
        self.assertIsNotNone(var, meta)
        self.assertNotIn('dm_alpha_t', var)
        self.assertNotIn('main0_a', var)
        self.assertEqual(len(meta['calls']), 1)


if __name__ == '__main__':
    unittest.main()
