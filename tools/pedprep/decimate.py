# Two ways to reach a ped budget:
#   uv   - quadric edge collapse that keeps the wedge UVs (clean source meshes)
#   bake - plain quadric collapse for a clean shape, new per-triangle UVs, and
#          the colour texture baked from the full-detail mesh (photogrammetry,
#          fragmented or card-heavy sources whose UV seams block decimation)
# usage: decimate.py in.obj out.obj out.png target_faces uv|bake
import os, shutil, sys
import pymeshlab

src, dst, dst_png, target, mode = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5]
merge = float(sys.argv[6]) if len(sys.argv) > 6 else 0.08      # % of the bounding-box diagonal
quality = float(sys.argv[7]) if len(sys.argv) > 7 else 0.3     # triangle-shape penalty
src_png = os.path.splitext(src)[0] + ".png"


def pct(v):
    return pymeshlab.PercentageValue(v) if hasattr(pymeshlab, "PercentageValue") else pymeshlab.Percentage(v)


def uv_decimate(ms):
    for attempt in range(4):
        if ms.current_mesh().face_number() <= target * 1.05:
            break
        ms.meshing_decimation_quadric_edge_collapse_with_texture(
            targetfacenum=target, qualitythr=0.3, extratcoordw=1.0, preserveboundary=False,
            boundaryweight=1.0, optimalplacement=True, preservenormal=True, planarquadric=True)
        print(f"  uv pass {attempt}: {ms.current_mesh().face_number()} faces")


ms = pymeshlab.MeshSet()
ms.load_new_mesh(src)
hi = ms.current_mesh_id()
m = ms.current_mesh()
print(f"decimate[{mode}]: {m.face_number()} faces, {m.vertex_number()} vertices, textures {m.texture_number() if hasattr(m, 'texture_number') else '?'} -> {target}")

done = False
if mode == "bake":
    try:
        ms.generate_copy_of_current_mesh()
        lo = ms.current_mesh_id()
        if merge > 0:
            ms.meshing_merge_close_vertices(threshold=pct(merge))
        ms.meshing_remove_duplicate_faces()
        ms.meshing_remove_unreferenced_vertices()
        for attempt in range(5):
            if ms.current_mesh().face_number() <= target * 1.05:
                break
            ms.meshing_decimation_quadric_edge_collapse(
                targetfacenum=target, qualitythr=quality, preserveboundary=False, preservenormal=True,
                preservetopology=False, optimalplacement=True, planarquadric=True, autoclean=True)
            print(f"  shape pass {attempt}: {ms.current_mesh().face_number()} faces")
        ms.compute_texcoord_parametrization_triangle_trivial_per_wedge(textdim=2048, border=3)
        name = os.path.splitext(os.path.basename(dst))[0] + "_baked.png"
        ms.transfer_attributes_to_texture_per_vertex(
            sourcemesh=hi, targetmesh=lo, attributeenum="Texture Color", upperbound=pct(3),
            textname=name, textw=2048, texth=2048, overwrite=False, pullpush=True)
        ms.set_current_mesh(lo)
        ms.save_current_mesh(dst, save_textures=True)
        baked = os.path.join(os.path.dirname(dst), name)
        if not os.path.exists(baked):
            raise RuntimeError("baked texture not written: " + baked)
        shutil.move(baked, dst_png)
        done = True
        print(f"decimate[bake]: {ms.current_mesh().face_number()} faces, baked {dst_png}")
    except Exception as e:
        print("bake failed, falling back to uv decimation:", repr(e))
        ms = pymeshlab.MeshSet()
        ms.load_new_mesh(src)

if not done:
    uv_decimate(ms)
    ms.save_current_mesh(dst, save_textures=False)
    shutil.copy(src_png, dst_png)
    m = ms.current_mesh()
    print(f"decimate[uv]: {m.face_number()} faces, {m.vertex_number()} vertices")
