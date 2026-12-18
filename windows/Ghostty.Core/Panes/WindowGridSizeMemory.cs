using System;
using System.Collections.Generic;

namespace Ghostty.Core.Panes;

/// <summary>
/// Outer window sizes remembered per terminal grid (columns x rows at a cell
/// pixel size). A program-driven resize_window request (CSI 8 t) that returns
/// to a grid the window already showed restores that window's exact outer size
/// instead of refitting the panel to an exact cell multiple: the launch
/// window is rarely a multiple of the cell size, and the unused remainder
/// pixels are part of the client rect capture checks compare against.
/// </summary>
internal sealed class WindowGridSizeMemory
{
    private readonly Dictionary<(int Columns, int Rows, uint CellWidthPx, uint CellHeightPx), (int Width, int Height)> _sizes = new();

    /// <summary>
    /// Remember the outer size that currently belongs to the grid the panel
    /// already laid out, without overwriting an earlier memory for the same
    /// grid (a layout that has not caught up yet must not replace it).
    /// </summary>
    internal void RememberIfMissing(int columns, int rows, uint cellWidthPx, uint cellHeightPx, int width, int height)
    {
        if (!Valid(columns, rows, cellWidthPx, cellHeightPx)) return;
        _sizes.TryAdd((columns, rows, cellWidthPx, cellHeightPx), (width, height));
    }

    /// <summary>Record the outer size produced by a resize_window request.</summary>
    internal void Remember(int columns, int rows, uint cellWidthPx, uint cellHeightPx, int width, int height)
    {
        if (!Valid(columns, rows, cellWidthPx, cellHeightPx)) return;
        _sizes[(columns, rows, cellWidthPx, cellHeightPx)] = (width, height);
    }

    /// <summary>The outer size last remembered for this grid, if any.</summary>
    internal bool TryRecall(int columns, int rows, uint cellWidthPx, uint cellHeightPx, out (int Width, int Height) size)
    {
        if (!Valid(columns, rows, cellWidthPx, cellHeightPx))
        {
            size = default;
            return false;
        }
        return _sizes.TryGetValue((columns, rows, cellWidthPx, cellHeightPx), out size);
    }

    /// <summary>
    /// The grid a resize_window pixel payload asks for. libghostty computes
    /// the payload as columns * cell pixels rounded up to a DIP and back, so
    /// the quotient is rounded to the nearest cell count rather than floored.
    /// </summary>
    internal static (int Columns, int Rows) GridForPixels(int widthPx, int heightPx, uint cellWidthPx, uint cellHeightPx)
    {
        if (widthPx <= 0 || heightPx <= 0 || cellWidthPx == 0 || cellHeightPx == 0) return (0, 0);
        return (
            (int)Math.Round((double)widthPx / cellWidthPx),
            (int)Math.Round((double)heightPx / cellHeightPx));
    }

    private static bool Valid(int columns, int rows, uint cellWidthPx, uint cellHeightPx) =>
        columns > 0 && rows > 0 && cellWidthPx > 0 && cellHeightPx > 0;
}
