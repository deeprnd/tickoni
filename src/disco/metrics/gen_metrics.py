from generate.types import *
from generate.write_codegen import write_codegen
from generate.write_docs import write_docs
from pathlib import Path

# Firedancer's book, where write_docs puts its metrics page, is not part of
# Tickoni (removed in 79f4447f4).  The page is written only where it exists.
BOOK_API_DIR = Path('../../../book/api')

def main():
    metrics = parse_metrics(Path('metrics.xml').read_text())
    metrics.layout()

    write_codegen(metrics)
    if BOOK_API_DIR.is_dir():
        write_docs(metrics)
    else:
        print(f'gen_metrics: {BOOK_API_DIR} does not exist; metrics docs page not written')

if __name__ == '__main__':
    main()
