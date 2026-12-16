using System;
using UnityEngine;

namespace RAiM.Companion
{
    // CompanionActor evaluates the VRM springs at order 12000.
    [DefaultExecutionOrder(12100)]
    [DisallowMultipleComponent]
    public sealed class NCharacterFringeClearance : MonoBehaviour
    {
        [Serializable]
        private struct Strand
        {
            public Transform simulatedTip;
            public Transform rootSkin;
            public Transform middleSkin;
            public Vector3 restTip;
            public Vector3 outward;
        }

        [SerializeField] private Strand[] strands = Array.Empty<Strand>();

        private void LateUpdate()
        {
            foreach (var strand in strands)
            {
                if (!strand.simulatedTip || !strand.rootSkin || !strand.middleSkin) continue;
                var tip = transform.InverseTransformPoint(strand.simulatedTip.position);
                var travel = tip - strand.restTip;
                float distance = travel.magnitude;
                float forward = Vector3.Dot(travel, strand.outward);
                float sideways = (travel - forward * strand.outward).magnitude;

                // Give the sweeping fringe room in front of the eyelashes. Measure in rig-local metres
                // so a scaled avatar responds proportionally and a resting strand keeps its authored pose.
                float clearance = 0.0055f * Mathf.SmoothStep(0f, 1f, Mathf.InverseLerp(0.0001f, 0.0015f, distance));
                float lift = Mathf.Clamp(clearance + 0.45f * sideways - forward, 0f, 0.015f);
                float moving = Mathf.SmoothStep(0f, 1f, Mathf.InverseLerp(0.0001f, 0.0007f, distance));

                // Bend from the root in the direction of the spring's lag. Small turns remain
                // visible, while fast head movements approach a finite deflection.
                var root = strand.rootSkin.parent;
                var middle = strand.middleSkin.parent;
                var rootToTip = tip - transform.InverseTransformPoint(root.position);
                float bending = Mathf.SmoothStep(0f, 1f, Mathf.InverseLerp(0.00002f, 0.00022f, distance));
                // The temples join the side hair. Give them the same initial response as the
                // centre but a shorter arc, so a sharp turn does not stretch that join.
                float arcScale = strand.outward.z * strand.outward.z;
                float sweep = BoundedTravel(travel.x, 25f, 0.034f * arcScale) * bending;
                float swingOut = BoundedTravel(Mathf.Max(0f, travel.z), 10f, 0.025f * arcScale) * bending;
                // On a nod the lower part of the lock slides up as it meets the forehead.
                float slide = BoundedTravel(Mathf.Max(0f, -travel.z), 12f, 0.013f * arcScale) * bending;
#if (UNITY_ANDROID || UNITY_IOS) && !UNITY_EDITOR
                // In the phone close-up, keep the fringe near the brow without reducing eyelash clearance.
                sweep *= 0.65f;
                swingOut *= 0.45f;
                slide *= 0.20f;
#endif

                // A side lock sweeping towards the nose follows the curve of the forehead.
                float inwardSweep = Mathf.Max(0f, -sweep * strand.outward.x);
                swingOut += inwardSweep / Mathf.Max(0.1f, strand.outward.z);
                var offset = transform.TransformVector(strand.outward * (lift * moving + 0.65f * inwardSweep));
                var bend = Quaternion.FromToRotation(rootToTip, rootToTip + new Vector3(sweep, 0f, swingOut));
                var worldBend = transform.rotation * bend * Quaternion.Inverse(transform.rotation);

                var slideUp = transform.TransformVector(Vector3.up * slide);
                strand.rootSkin.SetPositionAndRotation(root.position + offset, worldBend * root.rotation);
                strand.middleSkin.SetPositionAndRotation(root.position + worldBend * (middle.position - root.position)
                    + offset + slideUp, worldBend * middle.rotation);
            }
        }

        private static float BoundedTravel(float travel, float gain, float limit)
        {
            float scaled = gain * travel;
            return scaled * limit / (limit + Mathf.Abs(scaled) + 1e-8f);
        }

        private void OnDisable()
        {
            foreach (var strand in strands)
            {
                if (strand.rootSkin) strand.rootSkin.SetLocalPositionAndRotation(Vector3.zero, Quaternion.identity);
                if (strand.middleSkin) strand.middleSkin.SetLocalPositionAndRotation(Vector3.zero, Quaternion.identity);
            }
        }
    }
}
