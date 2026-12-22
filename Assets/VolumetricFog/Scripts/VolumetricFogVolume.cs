using System.Collections.Generic;
using UnityEngine;

[ExecuteAlways]
public sealed class VolumetricFogVolume : MonoBehaviour
{
    public enum Shape
    {
        Box,
        Sphere
    }

    private static readonly List<VolumetricFogVolume> ActiveVolumes = new();

    [Header("Volume")]
    public Shape shape = Shape.Box; // Selects the local intersection primitive.
    [Min(0f)] public float density = 0.8f; // Base density before noise and edge fading.
    [Min(0f)] public float edgeFade = 0.2f; // Width of the smooth transition near the boundary.
    public Color fogColor = new(0.72f, 0.8f, 0.9f, 1f); // Color accumulated by the shader.

    [Header("Density noise")]
    [Min(0f)] public float mainNoiseAmount = 0.55f; // Strength of the large-scale noise.
    [Min(0f)] public float detailNoiseAmount = 0.25f; // Strength of the small-scale noise.
    [Min(0.001f)] public float mainNoiseScale = 0.7f; // Spatial frequency of the large pattern.
    [Min(0.001f)] public float detailNoiseScale = 2.5f; // Spatial frequency of the detail pattern.
    public Vector3 noiseVelocity = new(0.03f, 0f, 0.02f); // World-space motion of both noise fields.

    private void OnEnable()
    {
        if (!ActiveVolumes.Contains(this))
            ActiveVolumes.Add(this);
    }

    private void OnDisable()
    {
        ActiveVolumes.Remove(this);
    }

    private void OnValidate()
    {
        density = Mathf.Max(0f, density);
        edgeFade = Mathf.Max(0f, edgeFade);
        mainNoiseAmount = Mathf.Max(0f, mainNoiseAmount);
        detailNoiseAmount = Mathf.Max(0f, detailNoiseAmount);
        mainNoiseScale = Mathf.Max(0.001f, mainNoiseScale);
        detailNoiseScale = Mathf.Max(0.001f, detailNoiseScale);
    }

    internal static int CopyActive(VolumetricFogVolume[] destination)
    {
        int count = Mathf.Min(ActiveVolumes.Count, destination.Length);
        int written = 0;

        for (int i = 0; i < ActiveVolumes.Count && written < count; i++)
        {
            VolumetricFogVolume volume = ActiveVolumes[i];
            if (volume != null && volume.isActiveAndEnabled)
                destination[written++] = volume;
        }

        return written;
    }
}
