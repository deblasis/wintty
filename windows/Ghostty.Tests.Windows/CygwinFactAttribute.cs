using System;
using Xunit;

namespace Ghostty.Tests.Windows;

/// <summary>
/// A Fact that skips itself when no Cygwin install is visible from this host.
/// xunit 2.x has no dynamic skip, so the decision is made where the framework
/// does look: Skip is read off the attribute at discovery. That is why
/// CygwinRoot caches -- discovery instantiates one of these per decorated
/// test.
/// </summary>
[AttributeUsage(AttributeTargets.Method, AllowMultiple = false)]
public sealed class CygwinFactAttribute : FactAttribute
{
    public CygwinFactAttribute()
    {
        Skip = CygwinRoot.Unavailable;
    }
}
