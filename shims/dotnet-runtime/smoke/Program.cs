// Checks that a layout's runtime loads and works: that it's the one in the layout and the patched build
// (Satori is its collector, CoreLib carries the commit it was built from, the VM has the sandbox entry
// point), that the JIT and the collector cope with allocation from several threads and large objects,
// and that the libraries' native parts load. Touches no crypto, ICU or network, which a bare container lacks.
//
//   dotnet Smoke.dll <layout> <commit the runtime was built from>
using System.Reflection;
using System.Runtime;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Text;
using System.Text.Json;

var coreLib = typeof( object ).Assembly;
var version = coreLib.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "unknown";
var folder = Path.GetDirectoryName( coreLib.Location )!;
Console.WriteLine( $"{RuntimeInformation.FrameworkDescription}, CoreLib {version}, from {folder}" );
Console.WriteLine( $"{RuntimeInformation.OSDescription}, {RuntimeInformation.RuntimeIdentifier}, {Environment.ProcessorCount} processors" );

if ( args.Length < 2 )
{
	Console.Error.WriteLine( "error: usage: Smoke.dll <layout> <commit the runtime was built from>" );
	return 2;
}

var layout = Path.GetFullPath( args[0] ).TrimEnd( Path.DirectorySeparatorChar ) + Path.DirectorySeparatorChar;
if ( !folder.StartsWith( layout, StringComparison.OrdinalIgnoreCase ) )
{
	Console.Error.WriteLine( $"error: the runtime came from {folder}, not from {layout}" );
	return 1;
}

// CoreLib's informational version ends with +<commit> (DotNetUseShippingVersions)
if ( !version.EndsWith( "+" + args[1].Trim(), StringComparison.OrdinalIgnoreCase ) )
{
	Console.Error.WriteLine( $"error: CoreLib's version {version} doesn't carry the commit {args[1]}" );
	return 1;
}

var gcSettings = GC.GetConfigurationVariables();
foreach ( var (name, value) in gcSettings.OrderBy( v => v.Key ) )
	Console.WriteLine( $"  GC {name} = {value}" );

// Satori lists a setting of its own; the stock collector has none of that name
if ( !gcSettings.ContainsKey( "SatoriGC" ) )
{
	Console.Error.WriteLine( "error: the collector isn't Satori (GC.GetConfigurationVariables has no SatoriGC)" );
	return 1;
}

// The host's entry point for marking a context sandboxed, looked up but not called
if ( typeof( AssemblyLoadContext ).GetMethod( "MarkSandboxed", BindingFlags.Instance | BindingFlags.NonPublic, Type.EmptyTypes ) is null )
{
	Console.Error.WriteLine( "error: AssemblyLoadContext has no MarkSandboxed: the runtime isn't the patched build" );
	return 1;
}

// Small objects from every core at once, kept alive in batches so some survive a collection
Parallel.For( 0, Environment.ProcessorCount, worker =>
{
	var kept = new List<object>();
	for ( var i = 0; i < 300_000; i++ )
	{
		kept.Add( i % 3 == 0 ? new byte[i % 512] : new StringBuilder().Append( worker ).Append( i ).ToString() );
		if ( kept.Count == 20_000 ) kept.Clear();
	}
} );

// Large objects, and a full, compacting collection with them alive
var large = new List<byte[]>();
for ( var i = 0; i < 64; i++ )
{
	var array = new byte[150_000 + i];
	array[^1] = (byte)i;
	large.Add( array );
}
GC.Collect( 2, GCCollectionMode.Forced, blocking: true, compacting: true );
for ( var i = 0; i < large.Count; i++ )
{
	if ( large[i][^1] != (byte)i )
	{
		Console.Error.WriteLine( $"error: large object {i} changed across a collection" );
		return 1;
	}
}

var json = JsonSerializer.Serialize( new Dictionary<string, int[]> { ["a"] = [1, 2, 3] } );
var back = JsonSerializer.Deserialize<Dictionary<string, int[]>>( json )!;
var sum = Enumerable.Range( 0, 1000 ).Select( i => i * 2 ).Where( i => i % 3 == 0 ).Sum();
var file = Path.Combine( Path.GetTempPath(), $"sbox-runtime-smoke-{Environment.ProcessId}.txt" );
File.WriteAllText( file, json );
var read = File.ReadAllText( file );
File.Delete( file );

if ( back["a"].Sum() != 6 || sum != 333_666 || read != json )
{
	Console.Error.WriteLine( "error: the libraries gave wrong answers" );
	return 1;
}

var info = GC.GetGCMemoryInfo( GCKind.Any );
Console.WriteLine( $"GC: {GC.CollectionCount( 0 )}/{GC.CollectionCount( 1 )}/{GC.CollectionCount( 2 )} collections (gen0/1/2), {GC.GetTotalAllocatedBytes() >> 20} MB allocated, heap {info.HeapSizeBytes >> 20} MB, {GCSettings.LatencyMode}" );
if ( GC.CollectionCount( 0 ) == 0 )
{
	Console.Error.WriteLine( "error: nothing was collected" );
	return 1;
}

Console.WriteLine( "smoke: OK" );
return 0;
