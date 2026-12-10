// Checks that a layout's runtime loads and works: that it's the one in the layout, that the JIT and the
// collector cope with allocation from several threads and large objects, and that the libraries' native
// parts load. Touches no crypto, ICU or network, which a bare container lacks.
using System.Reflection;
using System.Runtime;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

var coreLib = typeof( object ).Assembly;
var version = coreLib.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "unknown";
var folder = Path.GetDirectoryName( coreLib.Location )!;
Console.WriteLine( $"{RuntimeInformation.FrameworkDescription}, CoreLib {version}, from {folder}" );
Console.WriteLine( $"{RuntimeInformation.OSDescription}, {RuntimeInformation.RuntimeIdentifier}, {Environment.ProcessorCount} processors" );

if ( args.Length > 0 )
{
	var layout = Path.GetFullPath( args[0] ).TrimEnd( Path.DirectorySeparatorChar ) + Path.DirectorySeparatorChar;
	if ( !folder.StartsWith( layout, StringComparison.OrdinalIgnoreCase ) )
	{
		Console.Error.WriteLine( $"error: the runtime came from {folder}, not from {layout}" );
		return 1;
	}
}

foreach ( var (name, value) in GC.GetConfigurationVariables().OrderBy( v => v.Key ) )
	Console.WriteLine( $"  GC {name} = {value}" );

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
