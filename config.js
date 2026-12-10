// Configuração do Biolaboratório - Controle Laboratorial.
// Todas as unidades ficam na mesma base de dados (um projeto Supabase).
// As unidades e o acesso de cada usuário são cadastrados dentro do sistema, na aba Usuários.
window.INSUMOS_CONFIG = {
  supabaseUrl: 'https://nqazbvdlnnrlfhzhvepy.supabase.co',
  supabaseAnonKey: 'sb_publishable_CgzUUA0fFc3EMYCut9jodQ_UuU4MkYC', // chave pública (pode ficar no site; o banco protege os dados)
  dominioUsuarios: 'usuarios.insumos-sj.app',     // não mude depois de criar contas
};
