// Compiled by gen_snapshot.exe and by winbuild's macOS build of it; the outputs must be equal.
// Each part covers something that once made them differ, or could: see dart.patch.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

// Constant folding of NaN: x86 and arm64 give the result different signs.
@pragma('vm:prefer-inline')
double zero() => 0.0;
@pragma('vm:prefer-inline')
double minusOne() => -1.0;
@pragma('vm:never-inline')
List<double> nans(double x) => [
      zero() / zero(),
      math.sqrt(minusOne()),
      double.infinity * zero(),
      double.infinity - (double.infinity + zero()),
      double.nan,
      math.pow(x, 0.5).toDouble(),
      math.sin(x) + math.exp(x) + math.log(x),
    ];

Float32x4 simd(double x) =>
    (Float32x4(x, 1, 2, 3) / Float32x4.zero()).sqrt() * Float32x4.splat(-1);

// Suspend points: their ids depend on the order in which arguments are evaluated.
Future<int> plain(int n) async {
  var sum = 0;
  for (var i = 0; i < n; i++) {
    try {
      sum += await Future.value(i);
      if (i == 7) throw StateError('$i');
    } on StateError catch (e, s) {
      sum += e.message.length + s.toString().length;
      await Future<void>.delayed(Duration.zero);
    } finally {
      sum ^= await Future.microtask(() => i);
    }
  }
  return sum;
}

Stream<T> stream<T extends Object>(List<T> items, [int? limit]) async* {
  for (final item in items) {
    yield item;
    await null;
    if (limit != null) yield* stream<T>(items.sublist(1), null);
  }
}

Iterable<T> iterable<T>(T first, T Function(T) next, int n) sync* {
  var value = first;
  void step() => value = next(value);
  while (n-- > 0) {
    yield value;
    step();
  }
  yield* iterable(value, next, -1);
}

// Many classes and functions with equal sort keys, and identical code to share.
abstract class Shape implements Comparable<Shape> {
  const Shape(this.a, this.b);
  final int a, b;
  num get area;
  String get name => '$runtimeType:$a:$b';
  @override
  int compareTo(Shape other) => area.compareTo(other.area);
}

mixin Scaled on Shape {
  double scale = 1.5;
  num get scaled => area * scale;
}

class Square extends Shape { const Square(int a) : super(a, a); @override num get area => a * a; }
class Rect extends Shape { const Rect(super.a, super.b); @override num get area => a * b; }
class Oval extends Shape { const Oval(super.a, super.b); @override num get area => a * b * math.pi / 4; }
class Kite extends Shape { const Kite(super.a, super.b); @override num get area => a * b / 2; }
class Line extends Shape { const Line(super.a, super.b); @override num get area => 0; }
class Dot extends Shape { const Dot() : super(0, 0); @override num get area => 0; }
class Big extends Shape with Scaled { Big(super.a, super.b); @override num get area => a * b; }
class Huge extends Shape with Scaled { Huge(super.a, super.b); @override num get area => a * b; }

enum Level { low, mid, high;
  Level get next => Level.values[(index + 1) % Level.values.length]; }

extension type Id(int value) { Id get twice => Id(value * 2); }

// Calls into Windows: the calling convention must be the Windows one.
final class Point extends Struct {
  @Double() external double x;
  @Int32() external int y;
  @Array(3) external Array<Uint8> z;
}
typedef MixNative = Double Function(Int8, Float, Pointer<Void>, Double, Int64, Float, Point);
typedef Mix = double Function(int, double, Pointer<Void>, double, int, double, Point);
double callback(int a, double b, Pointer<Void> c, double d, int e, double f, Point g) =>
    a + b + c.address + d + e + f + g.x + g.y + g.z[1];
@Native<Int32 Function(Pointer<Void>, IntPtr)>(symbol: 'wb_check', isLeaf: true)
external int leaf(Pointer<Void> p, int n);
@Native<Point Function(Point, Int32)>(symbol: 'wb_point')
external Point point(Point p, int n);

(int, {String text, Level level}) record(Object? value) => switch (value) {
      int n when n > 3 => (n, text: 'n', level: Level.high),
      [int a, _, ...] => (a, text: 'list', level: Level.mid),
      {'k': String s} => (s.length, text: s, level: Level.low),
      Rect(:final a, b: > 2) => (a, text: 'rect', level: Level.low.next),
      _ => (0, text: '', level: Level.low),
    };

late final Map<String, Object?> table = {
  for (final l in Level.values) l.name: l.index,
  'json': jsonDecode('{"a":[1,2.5,"\u00e9",null,true]}'),
  'match': RegExp(r'(?<word>\p{L}+)\s(\d{2,})', unicode: true).firstMatch('abc 123')?.namedGroup('word'),
  'big': BigInt.parse('123456789012345678901234567890').modPow(BigInt.from(65537), BigInt.from(99991)),
};

@pragma('vm:entry-point')
Future<void> main(List<String> args) async {
  final n = args.length;
  final shapes = <Shape>[const Square(2), Rect(n, 3), const Oval(3, 1), Kite(n, n), const Line(1, 2), const Dot(), Big(n, 4), Huge(4, n)]..sort();
  print(shapes.map((s) => s.name).join(','));
  print(nans(n.toDouble()));
  print(simd(n.toDouble()));
  print(await plain(n));
  await for (final s in stream(args, n)) {
    print(s);
  }
  print(iterable<double>(n.toDouble(), (d) => d / 3, 5).toList());
  print([record(n), record(args), record({'k': 'v'}), record(shapes.last)]);
  print(Id(n).twice.value);
  print(table);
  final data = ByteData(16)..setFloat32(0, n / 7)..setInt64(8, n * 0x7fffffffffff, Endian.little);
  print(base64Encode(data.buffer.asUint8List()));
  final native = NativeCallable<MixNative>.isolateLocal(callback, exceptionalReturn: double.nan);
  final mix = native.nativeFunction.asFunction<Mix>();
  if (n > 100) print(mix(1, 2, nullptr, 3, leaf(nullptr, n), 5, point(Struct.create<Point>(), n)));
  native.close();
  await runZonedGuarded(() => Future<void>.error(n), (e, s) => print(e.hashCode ^ identityHashCode(s)));
}
