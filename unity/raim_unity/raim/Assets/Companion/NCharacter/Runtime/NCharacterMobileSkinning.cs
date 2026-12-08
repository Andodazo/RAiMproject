using UnityEngine;

namespace RAiM.Companion
{
    [DisallowMultipleComponent]
    [RequireComponent(typeof(SkinnedMeshRenderer))]
    public sealed class NCharacterMobileSkinning : MonoBehaviour
    {
        [SerializeField] private SkinnedMeshRenderer[] otherRenderers;

        // Hair is the first submesh of N_Head. The remaining submeshes share
        // the facial expressions and use the original mobile skinning.
        private const int HairSubmesh = 0;
        private static int activeHeads;
        private SkinnedMeshRenderer head;
        private Mesh sourceMesh;
        private Mesh mobileMesh;
        private SkinQuality[] previousQualities;
        private bool applied;

        private void OnEnable()
        {
            if (Application.platform == RuntimePlatform.Android) Apply();
        }

        private void Apply()
        {
            if (applied || (activeHeads == 0 && QualitySettings.skinWeights != SkinWeights.TwoBones)) return;
            head = GetComponent<SkinnedMeshRenderer>();
            if (!mobileMesh)
            {
                sourceMesh = head.sharedMesh;
                mobileMesh = CreateMobileMesh(sourceMesh);
                previousQualities = new SkinQuality[otherRenderers.Length];
            }

            for (int i = 0; i < otherRenderers.Length; i++)
            {
                previousQualities[i] = otherRenderers[i].quality;
                if (previousQualities[i] != SkinQuality.Bone1) otherRenderers[i].quality = SkinQuality.Bone2;
            }
            head.sharedMesh = mobileMesh;
            if (activeHeads++ == 0) QualitySettings.skinWeights = SkinWeights.FourBones;
            applied = true;
        }

        private static Mesh CreateMobileMesh(Mesh source)
        {
            var hair = new bool[source.vertexCount];
            foreach (int vertex in source.GetIndices(HairSubmesh)) hair[vertex] = true;
            var weights = source.boneWeights;
            for (int i = 0; i < weights.Length; i++)
            {
                var w = weights[i];
                if (hair[i] || w.weight2 <= 0f) continue;
                float total = w.weight0 + w.weight1;
                w.weight0 /= total;
                w.weight1 /= total;
                w.weight2 = w.weight3 = 0f;
                w.boneIndex2 = w.boneIndex3 = 0;
                weights[i] = w;
            }
            var mesh = Instantiate(source);
            mesh.name = source.name + " (Mobile)";
            mesh.boneWeights = weights;
            return mesh;
        }

        private void OnDisable()
        {
            if (!applied) return;
            applied = false;
            if (head && head.sharedMesh == mobileMesh) head.sharedMesh = sourceMesh;
            for (int i = 0; i < otherRenderers.Length; i++)
                if (otherRenderers[i]) otherRenderers[i].quality = previousQualities[i];
            if (--activeHeads == 0 && QualitySettings.skinWeights == SkinWeights.FourBones)
                QualitySettings.skinWeights = SkinWeights.TwoBones;
        }

        private void OnDestroy()
        {
            if (mobileMesh) Destroy(mobileMesh);
        }
    }
}
