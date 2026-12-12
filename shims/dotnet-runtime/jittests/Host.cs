using System;
using System.Linq;
using System.Reflection;

namespace Xunit
{
    // What the tests' [Fact] needs; they run as plain methods here
    [AttributeUsage(AttributeTargets.Method)]
    public sealed class FactAttribute : Attribute { }
}

// Runs one of the compiled JIT regression tests: each is a public static int TestEntryPoint() with [Fact],
// in a class named after its test, returning 100 on a pass. One test per process, so the caller sets the
// tiering for it. With no argument, lists the tests.
public static class Host
{
    public static int Main(string[] args)
    {
        var tests = typeof(Host).Assembly.GetTypes()
            .Select(t => t.GetMethod("TestEntryPoint", BindingFlags.Public | BindingFlags.Static, Type.EmptyTypes))
            .Where(m => m is not null && m.ReturnType == typeof(int) && m.GetCustomAttribute<Xunit.FactAttribute>() is not null)
            .ToDictionary(m => m.DeclaringType.Name);

        if (args.Length == 0)
        {
            foreach (string name in tests.Keys.OrderBy(n => n, StringComparer.Ordinal))
            {
                Console.WriteLine(name);
            }
            return 0;
        }

        if (!tests.TryGetValue(args[0], out MethodInfo test))
        {
            Console.Error.WriteLine($"No test {args[0]}");
            return 2;
        }

        // The racing tests return a pass at once on one processor, where nothing can race: that's no pass here
        if (Environment.ProcessorCount < 2)
        {
            Console.Error.WriteLine($"error: {Environment.ProcessorCount} processor(s); the tests need 2 or more to race");
            return 3;
        }

        Console.WriteLine($"{args[0]} on {System.Runtime.InteropServices.RuntimeInformation.FrameworkDescription} ({typeof(object).Assembly.Location})");
        return (int)test.Invoke(null, null);
    }
}